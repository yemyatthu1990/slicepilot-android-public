package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.delay

/**
 * For a few seconds after a print starts, a printer can still report how the print *before* it ended.
 * Taken at face value that ends the new print at once ("Print completed", monitoring over). So an end
 * state is held back until the new print has been seen running, for at most [holdMs].
 */
internal class NewPrintGate(
    justStarted: Boolean,
    holdMs: Long = 30_000L,
    private val nowMs: () -> Long = { android.os.SystemClock.elapsedRealtime() },
) {
    private val holdUntilMs = nowMs() + holdMs
    private var waiting = justStarted

    init {
        awaitingNewPrint = justStarted
    }

    /** False for an end state that may still belong to the previous print. */
    fun accepts(state: PrintJobState): Boolean {
        val running =
            !state.isTerminal && state != PrintJobState.IDLE && state != PrintJobState.CONNECTING
        if (waiting && (running || nowMs() >= holdUntilMs)) {
            waiting = false
            awaitingNewPrint = false
        }
        return !waiting || !state.isTerminal
    }

    /** Returns once [accepts] would be true: for a printer that may never report the same state again. */
    suspend fun await(state: PrintJobState) {
        while (!accepts(state)) delay(holdUntilMs - nowMs())
    }

    companion object {
        /** True until the print that just started shows up: [LanPrintMonitor.latchState] lets go meanwhile. */
        @Volatile
        var awaitingNewPrint = false
            private set
    }
}
