package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/**
 * The app's side of [StockPartSkip] while a print runs, the same over Wi-Fi and the ELEGOO cloud.
 *
 * [status] is what the printer reported last (null without a connection), [refresh] asks it for more.
 * [setNozzle] must send its command only once: a repeated one could arrive at a later question.
 */
internal class PartSkipper(
    private val status: () -> PrintStatus?,
    private val refresh: suspend () -> Unit,
    private val setNozzle: suspend (Int) -> Unit,
    private val checkEveryMs: Long = CHECK_EVERY_MS,
) {
    /** Takes until the next question in the file, plus one to four minutes. */
    suspend fun skip(
        plan: StockPartSkip.Plan?,
        name: String,
    ): LanPrintMonitor.SkipResult {
        val want = plan?.parts?.indexOfFirst { it.name == name } ?: -1
        val start = status()
        if (plan == null || want < 0 || start == null || start.state != PrintJobState.PRINTING) return LanPrintMonitor.SkipResult.REFUSED
        if (start.totalLayer > 0 && start.currentLayer >= start.totalLayer) return LanPrintMonitor.SkipResult.REFUSED
        val job = start.filename

        fun running() = status()?.let { it.filename == job && it.state.isInProgress && it.state != PrintJobState.CONNECTING } == true
        var layer = 0
        var over = false

        // The next print may well be the same file: its parts are not this one's.
        fun ended() =
            status()?.let {
                it.state.isTerminal || it.state == PrintJobState.STOPPING || it.state == PrintJobState.IDLE ||
                    (it.filename.isNotBlank() && it.filename != job) || it.currentLayer in 1 until layer
            } == true
        var talk = StockPartSkip.Talk(plan, want)
        var missed = 0
        var heated = false
        var heatedAt = 0L

        suspend fun heat() {
            heated = true
            setNozzle(plan.hot)
            heatedAt = System.nanoTime()
        }
        try {
            // A connection that comes back within the wait carries on; a print that ends doesn't.
            var gone = 0
            while (gone < MAX_GONE) {
                delay(checkEveryMs)
                refresh()
                over = over || ended()
                if (over) return LanPrintMonitor.SkipResult.NOT_CONFIRMED
                if (!running()) {
                    gone++
                    continue
                }
                gone = 0
                val now = status() ?: continue
                layer = maxOf(layer, now.currentLayer)
                if (now.state != PrintJobState.PRINTING) continue
                if (now.currentLayer < StockPartSkip.HEAT_FROM_LAYER) continue
                val target = now.nozzleTarget.toInt()
                when (talk.on(target)) {
                    StockPartSkip.Talk.Step.HEAT -> heat()
                    StockPartSkip.Talk.Step.SKIPPED -> {
                        StockPartSkip.setSkipped(job, StockPartSkip.skippedIn(job) + name)
                        return LanPrintMonitor.SkipResult.SKIPPED
                    }
                    StockPartSkip.Talk.Step.MISSED -> {
                        if (++missed == TRIES) return LanPrintMonitor.SkipResult.NOT_CONFIRMED
                        talk = StockPartSkip.Talk(plan, want)
                        heat()
                    }
                    StockPartSkip.Talk.Step.NOTHING ->
                        // Not sent yet, the command got lost, or the file has set its own temperature since.
                        if (!talk.talking && target != plan.hot && (!heated || System.nanoTime() - heatedAt > RESEND_NS)) heat()
                }
            }
            return LanPrintMonitor.SkipResult.NOT_CONFIRMED
        } finally {
            // Not after the print: that would heat a printer that nobody is using.
            if (heated && !over && !talk.talking && running()) withContext(NonCancellable) { setNozzle(plan.temp) }
        }
    }

    companion object {
        const val CHECK_EVERY_MS = 1_500L
        private const val TRIES = 3
        private const val MAX_GONE = 40
        private const val RESEND_NS = 8_000_000_000L
    }
}
