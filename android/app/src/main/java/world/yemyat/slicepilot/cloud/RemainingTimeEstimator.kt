package world.yemyat.slicepilot.cloud

import kotlin.math.roundToInt

/**
 * Keeps the time left calm: it follows the printer's own number, corrected by how fast the print
 * really goes, and works on the whole duration (`elapsed + remaining`) so that single percent steps,
 * odd values and late cloud reports don't make it jump. Same rules as `RemainingTimeEstimator.swift`.
 */
internal class RemainingTimeEstimator {
    private var activeFilename: String? = null
    private var smoothedTotalSec: Double? = null
    private var lastSeenElapsed = 0
    private var lastSampledProgress = 0
    private var lastObservedTotal: Double? = null
    private var lastSpeedMode: Int? = null
    private var lastOutputSec: Int? = null

    fun reset(filename: String? = null) {
        activeFilename = filename?.ifBlank { null }
        smoothedTotalSec = null
        lastOutputSec = null
        lastSeenElapsed = 0
        lastSampledProgress = 0
        lastObservedTotal = null
        lastSpeedMode = null
    }

    fun smooth(status: PrintStatus): PrintStatus {
        when (status.state) {
            PrintJobState.COMPLETED -> {
                reset()
                return status.copy(remainingSec = 0)
            }
            PrintJobState.IDLE, PrintJobState.STOPPED, PrintJobState.ERROR -> {
                reset()
                return status
            }
            PrintJobState.CONNECTING -> return status
            PrintJobState.PAUSED, PrintJobState.PAUSING -> {
                // A pause doesn't change how much is left to print.
                val frozen =
                    lastOutputSec
                        ?: smoothedTotalSec?.let { (it - status.elapsedSec).roundToInt().coerceAtLeast(0) }
                        ?: return status
                lastOutputSec = frozen
                return status.copy(remainingSec = frozen)
            }
            PrintJobState.PRINTING, PrintJobState.RESUMING, PrintJobState.STOPPING -> Unit
        }

        val active = activeFilename
        if (status.filename.isNotBlank() && active != null && active != status.filename) {
            reset(status.filename)
        } else if (lastSeenElapsed > 120 && status.elapsedSec <= 30 && (lastSampledProgress < 5 || status.progress <= 2)) {
            // The same file again.
            reset(status.filename)
        }
        if (status.filename.isNotBlank()) activeFilename = status.filename

        // A report from before the last one, such as a cloud poll that is behind the live messages.
        lastOutputSec?.let { if (status.elapsedSec < lastSeenElapsed) return status.copy(remainingSec = it) }

        val dt = (status.elapsedSec - lastSeenElapsed).coerceAtLeast(0)
        val progressAdvanced = status.progress > lastSampledProgress
        val speedChanged = lastSpeedMode != null && lastSpeedMode != status.speedMode
        lastSeenElapsed = maxOf(lastSeenElapsed, status.elapsedSec)
        lastSpeedMode = status.speedMode

        // Only at a new percent: in between, elapsed / percent keeps growing and then falls back.
        if (status.progress in 5..99 && status.elapsedSec > 0) {
            val joinedMidPrint = lastObservedTotal == null && status.progress >= 10 && status.elapsedSec >= 120
            if (progressAdvanced || joinedMidPrint) {
                lastSampledProgress = status.progress
                lastObservedTotal = status.elapsedSec * 100.0 / status.progress
            }
        }

        targetTotal(status)?.let { target ->
            val current = smoothedTotalSec
            smoothedTotalSec =
                if (current == null) {
                    target
                } else {
                    val nearEnd = status.progress >= 96 || (status.remainingSec ?: Int.MAX_VALUE) <= 120
                    val share =
                        when {
                            speedChanged -> 0.40
                            nearEnd -> 0.35
                            progressAdvanced -> 0.18
                            dt > 0 -> 0.12
                            else -> 0.06
                        }
                    val maxStep =
                        when {
                            speedChanged -> 180.0
                            nearEnd -> 60.0
                            else -> (maxOf(1, dt) * 1.5).coerceIn(12.0, 60.0)
                        }
                    current + ((target - current) * share).coerceIn(-maxStep, maxStep)
                }.coerceAtLeast(status.elapsedSec.toDouble())
        }

        val total = smoothedTotalSec ?: return status
        var left = (total - status.elapsedSec).roundToInt().coerceAtLeast(0)
        lastOutputSec?.let { if (!speedChanged && left > it && left - it <= UPWARD_DEADBAND_SEC) left = it }
        lastOutputSec = left
        return status.copy(remainingSec = left)
    }

    private fun targetTotal(status: PrintStatus): Double? {
        val observed = lastObservedTotal
        // Printers send 0 while they heat up.
        val printer =
            status.remainingSec
                ?.takeIf { it > 0 || status.progress >= 99 }
                ?.let { (status.elapsedSec + it.coerceAtLeast(0)).toDouble().coerceAtMost(MAX_TOTAL_SEC) }
                ?: return observed?.takeIf { status.progress >= 5 && status.elapsedSec >= 60 }?.coerceAtMost(MAX_TOTAL_SEC)
        if (observed == null || observed <= printer || status.progress !in 10..95 || status.elapsedSec < 120) return printer
        val weight =
            when {
                status.progress <= 40 -> (status.progress - 10) / 30.0 * 0.55
                status.progress <= 80 -> 0.55
                else -> (95 - status.progress) / 15.0 * 0.55
            }
        return printer * (1 - weight) + minOf(observed, printer * 2.5, MAX_TOTAL_SEC) * weight
    }

    private companion object {
        const val MAX_TOTAL_SEC = 48.0 * 3600.0
        const val UPWARD_DEADBAND_SEC = 45
    }
}
