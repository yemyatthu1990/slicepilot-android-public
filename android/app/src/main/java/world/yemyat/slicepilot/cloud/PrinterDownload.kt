package world.yemyat.slicepilot.cloud

import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import org.json.JSONObject

/**
 * The last steps of a cloud print. The printer fetches the G-code itself: 1057 asks for it, 6006
 * messages say how far it got, 1058 calls it off. Then 1020 starts the print.
 *
 * A big file on a slow connection takes many minutes, so only silence ends the wait. The "completed"
 * message can get lost: when the printer goes quiet, [fileArrived] asks the cloud whether the file is
 * there. ELEGOO's elegoo-link does both.
 *
 * When the connection fails, 1057 and 1020 are sent once more over a new one. The printer may have got
 * the first one all the same, with only its answer lost.
 *
 * The printer takes a file only while idle. An older download keeps it busy too: one from another app, or
 * from before this app was closed. So a refused request is sent again after calling that one off. If it has
 * stalled, the printer holds on to it for up to an hour (firmware 02.02.00.03).
 */
internal class PrinterDownload(
    private val taskId: String,
    /** Sends a command and waits for the printer's answer: null when it accepted, else the error. */
    private val send: (method: Int, params: JSONObject, timeoutMs: Long) -> String?,
    /** Connects again if the error is a failed connection: null when that worked, else what to report. */
    private val reconnect: suspend (error: String) -> String?,
    /** What the printer is doing (`machine_status.status`), null when it doesn't say. */
    private val machineStatus: suspend () -> Int?,
    private val fileArrived: suspend () -> Boolean,
    /** Percent downloaded, null as long as the printer hasn't said. */
    private val onProgress: (Int?) -> Unit,
    private val sleep: suspend (Long) -> Unit = { delay(it) },
    private val clock: () -> Long = SystemClock::elapsedRealtime,
) {
    sealed interface Outcome {
        data object Done : Outcome

        data class Refused(val message: String) : Outcome

        /** Refused because the printer isn't idle: [machineStatus] is what it is doing. */
        data class Busy(val machineStatus: Int?) : Outcome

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
        val startedAt = clock()
        try {
            var error = request(params)
            if (error == BUSY && currentCoroutineContext().isActive) {
                val doing = endOldDownload()
                if (doing != null && doing != IDLE) return Outcome.Busy(doing)
                // The app can have been frozen in the background since.
                if (clock() - startedAt < STALE_MS) error = request(params)
                if (error == BUSY) return Outcome.Busy(machineStatus())
            }
            if (error != null) return Outcome.Refused(error)
            // [send] blocks, so a cancel during it only shows up here.
            currentCoroutineContext().ensureActive()
            onProgress(null)
            return await()
        } catch (e: CancellationException) {
            // Otherwise the printer goes on fetching a file nobody will start.
            withContext(NonCancellable) { callOff() }
            throw e
        }
    }

    private suspend fun request(params: JSONObject): String? =
        sendWithRetry(1057, params, STALE_MS) {
            // Still fetching for the first request, the printer would refuse the second as busy.
            callOff()
            state = State()
        }

    /** Returns what the printer is doing afterwards. Busy with anything else, it refuses 1058 and goes on. */
    private suspend fun endOldDownload(): Int? {
        callOff()
        var doing = machineStatus()
        var tries = 0
        while (doing == DOWNLOADING && tries++ < END_TRIES) {
            sleep(1_000)
            doing = machineStatus()
        }
        state = State()
        return doing
    }

    /** Null when the print started, else the error. */
    suspend fun startPrint(params: JSONObject): String? {
        var mayHaveArrived = false
        val error = sendWithRetry(1020, params, START_AGAIN_MS) { mayHaveArrived = TIMEOUT in it }
        // Then the printer is busy with this very print: only its first answer got lost.
        return error.takeUnless { mayHaveArrived && it == BUSY }
    }

    /** Waits a second, as elegoo-link does: "cancelled" can come late and would end the next download. */
    private suspend fun callOff() {
        send(1058, JSONObject().put("taskID", taskId), 5_000)
        sleep(1_000)
    }

    private suspend fun sendWithRetry(
        method: Int,
        params: JSONObject,
        withinMs: Long,
        beforeRetry: suspend (error: String) -> Unit,
    ): String? {
        val sentAt = clock()
        val error = send(method, params, 20_000) ?: return null
        reconnect(error)?.let { return it }
        currentCoroutineContext().ensureActive()
        beforeRetry(error)
        // The app can have been frozen in the background since.
        if (clock() - sentAt >= withinMs) return error
        return send(method, params, 20_000).also { currentCoroutineContext().ensureActive() }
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

    companion object {
        /** `machine_status.status` of a Centauri Carbon 2. */
        const val IDLE = 1
        const val DOWNLOADING = 11
        const val MAKING_VIDEO = 12

        /** Asks on its screen whether to go on with a print that a power cut ended. */
        const val ASKING_TO_RESUME = 15

        private val BUSY get() = CloudPrintManager.friendlyErrorCode(1009)
        private const val END_TRIES = 4

        private const val IN_PROGRESS = 0
        private const val COMPLETED = 1
        private const val FAILED = 3 // 2 is cancelled

        private const val POLL_MS = 500L
        private const val LOOK_AFTER_MS = 60_000L
        private const val LOOK_EVERY_MS = 10_000L
        private const val GIVE_UP_MS = 180_000L
        private const val FROZEN_MS = 5_000L
        private const val STALE_MS = 600_000L

        /** Any later, the print could be over already and a second one would start on top of it. */
        private const val START_AGAIN_MS = 120_000L

        private val TIMEOUT = Regex("timed out|timeout", RegexOption.IGNORE_CASE)
    }
}
