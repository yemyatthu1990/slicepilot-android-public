package world.yemyat.slicepilot.cloud

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

class RemainingTimeEstimatorTest {
    private fun printing(elapsed: Int, progress: Int, left: Int?, speed: Int = 1, file: String = "a.gcode") =
        PrintStatus(PrintJobState.PRINTING, filename = file, progress = progress, elapsedSec = elapsed, remainingSec = left, speedMode = speed, live = true)

    /** A two hour print on a Centauri Carbon 2, one message a second, 100 s of heating: the case that jumped between 1 minute and 2 hours. */
    @Test
    fun twoHourPrintCountsDownWithoutJumps() {
        val estimator = RemainingTimeEstimator()
        var raw = PrintStatus()
        var before: Int? = null
        for (t in 1..7200) {
            val minute = if (t % 60 == 1) ""","remaining_time_sec":${(7200 - t + 59) / 60 * 60}""" else ""
            val json = """{"machine_status":{"progress":${t * 100 / 7200}},"print_status":{"state":"printing","filename":"a.gcode","print_duration":$t,"total_duration":${t + 100}$minute}}"""
            raw = LanPrintMonitor.mergePrintStatus(raw, JSONObject(json))
            val left = estimator.smooth(raw).remainingSec!!
            assertTrue("$left s at $t", abs(left - (7200 - t)) <= 120)
            before?.let { assertTrue("$it to $left at $t", left - it in -30..0) }
            before = left
        }
    }

    @Test
    fun withoutPrinterEstimateItDoesNotJumpAtEachPercent() {
        val estimator = RemainingTimeEstimator()
        var before: Int? = null
        for (t in 1..7000 step 2) {
            val left = estimator.smooth(printing(t, t * 100 / 7200, null)).remainingSec ?: continue
            before?.let { assertTrue("$it to $left at $t", abs(left - it) < 60) }
            before = left
            if (t > 1000) assertTrue("$left s at $t", abs(left - (7200 - t)) < 400)
        }
        assertTrue(before != null)
    }

    @Test
    fun staysWhilePausedAndIgnoresLateReports() {
        val estimator = RemainingTimeEstimator()
        assertEquals(3000, estimator.smooth(printing(1000, 25, 3000)).remainingSec)
        assertEquals(3000, estimator.smooth(printing(1000, 25, 90).copy(state = PrintJobState.PAUSED)).remainingSec)
        assertEquals(3000, estimator.smooth(printing(940, 24, 3060)).remainingSec)
    }

    @Test
    fun startsOverWithTheNextPrint() {
        val estimator = RemainingTimeEstimator()
        estimator.smooth(printing(1000, 25, 3000))
        assertEquals(600, estimator.smooth(printing(5, 0, 600, file = "b.gcode")).remainingSec)
        assertEquals(0, estimator.smooth(printing(600, 100, 5, file = "b.gcode").copy(state = PrintJobState.COMPLETED)).remainingSec)
        assertEquals(900, estimator.smooth(printing(5, 0, 900, file = "b.gcode")).remainingSec)
    }

    @Test
    fun aSlowerPrintGetsMoreTime() {
        // Silent mode: the slicer's 60 minutes take twice as long.
        val estimator = RemainingTimeEstimator()
        var left = 0
        for (t in 1..3600) left = estimator.smooth(printing(t, t * 100 / 7200, 3600 - t / 2, speed = 0)).remainingSec!!
        assertTrue("$left", left in 2200..3600)
    }
}
