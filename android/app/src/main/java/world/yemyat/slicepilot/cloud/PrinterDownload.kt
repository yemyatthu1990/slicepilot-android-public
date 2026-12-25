package world.yemyat.slicepilot.cloud

import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import org.json.JSONObject

/**
 * The step of a cloud print in which the printer fetches the G-code itself: 1057 asks for it, 6006
 * messages say how far it got, 1058 calls it off.
 *
 * A big file on a slow connection takes many minutes, so only silence ends the wait. The "completed"
 * message can get lost: when the printer goes quiet, [fileArrived] asks the cloud whether the file is
 * there. ELEGOO's elegoo-link does both.
 */
internal class PrinterDownload(
    private val taskId: String,
    /** Sends a command and waits for the printer's answer: null when it accepted, else the error. */
    private val send: (method: Int, params: JSONObject, timeoutMs: Long) -> String?,
    private val fileArrived: suspend () -> Boolean,
    /** Percent downloaded, null as long as the printer hasn't said. */
    private val onProgress: (Int?) -> Unit,
    private val sleep: suspend (Long) -> Unit = { delay(it) },
    private val clock: () -> Long = SystemClock::elapsedRealtime,
) {
    sealed interface Outcome {
        data object Done : Outcome

        data class Refused(val message: String) : Outcome

        data class Failed(val status: Int) : Outcome

        data object TimedOut : Outcome
    }

    private data class State(val messages: Int = 0, val status: Int = IN_PROGRESS, val percent: Int? = null)

    @Volatile private var state = State()

    /** Takes the `result` of a 6006 message. The first final status stands. */
    @Synchronized
    fun onMessage(result: JSONObject) {
        if (result.optString("taskID") != taskId || state.status != IN_PROGRESS) return
        state =
            State(
                messages = state.messages + 1,
                status = result.optInt("status").takeIf { it in COMPLETED..FAILED } ?: IN_PROGRESS,
                percent = result.optInt("progress", -1).takeIf { it >= 0 }?.coerceAtMost(100) ?: state.percent,
            )
    }

    suspend fun run(
        filename: String,
        url: String,
        md5: String,
    ): Outcome {
        val params = JSONObject().put("filename", filename).put("url", url).put("md5", md5).put("taskID", taskId)
        send(1057, params, 20_000)?.let { return Outcome.Refused(it) }
        try {
            // [send] blocks, so a cancel during it only shows up here.
            currentCoroutineContext().ensureActive()
            onProgress(null)
            return await()
        } catch (e: CancellationException) {
            // Otherwise the printer goes on fetching a file nobody will start.
            send(1058, JSONObject().put("taskID", taskId), 5_000)
            throw e
        }
    }

    private suspend fun await(): Outcome {
        var seen = 0
        var quietMs = 0L
        var heardAt = clock()

        // Back after a long spell in the background, a print starting by itself would be a surprise.
        fun arrived() = if (clock() - heardAt < STALE_MS) Outcome.Done else Outcome.TimedOut

        while (true) {
            val now = state
            if (now.status == COMPLETED) return arrived()
            if (now.status != IN_PROGRESS) return Outcome.Failed(now.status)
            if (now.messages != seen) {
                seen = now.messages
                quietMs = 0
                heardAt = clock()
                onProgress(now.percent)
            } else if (quietMs >= GIVE_UP_MS) {
                return Outcome.TimedOut
            }
            val lookAfterMs = if (now.percent == 100) LOOK_EVERY_MS else LOOK_AFTER_MS
            if (quietMs >= lookAfterMs && quietMs % LOOK_EVERY_MS == 0L && fileArrived()) return arrived()

            val sleptAt = clock()
            sleep(POLL_MS)
            quietMs += POLL_MS
            // Frozen in the background, the app may have missed messages: look for the file right away.
            if (clock() - sleptAt >= FROZEN_MS) quietMs = maxOf(quietMs, LOOK_AFTER_MS)
        }
    }

    private companion object {
        const val IN_PROGRESS = 0
        const val COMPLETED = 1
        const val FAILED = 3 // 2 is cancelled

        const val POLL_MS = 500L
        const val LOOK_AFTER_MS = 60_000L
        const val LOOK_EVERY_MS = 10_000L
        const val GIVE_UP_MS = 180_000L
        const val FROZEN_MS = 5_000L
        const val STALE_MS = 600_000L
    }
}
