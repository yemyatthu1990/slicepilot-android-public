package world.yemyat.slicepilot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PrintServiceJobsTest {
    private val jobs = PrintServiceJobs()

    @Test
    fun aStartedPrintIsNoLongerBeingSent() {
        assertTrue(jobs.none)
        val print = jobs.startSending("CC2", "Uploading")
        assertFalse(jobs.none)

        val session = jobs.startWatching()
        assertNull(jobs.sending.value)
        assertEquals(session, jobs.session)
        assertFalse("the end of sending must not end the service of the running print", jobs.stopSending(print))
        assertFalse(jobs.none)

        jobs.stopWatching()
        assertTrue(jobs.none)
    }

    @Test
    fun aFailedOrCancelledPrintLeavesNothingBehind() {
        val print = jobs.startSending("CC2", "Uploading")
        assertTrue(jobs.stopSending(print))
        assertTrue(jobs.none)
        assertFalse(jobs.stopSending(print))
    }

    @Test
    fun theEndOfThePreviousPrintDoesNotEndTheOneBeingSent() {
        jobs.startWatching()
        val next = jobs.startSending("CC2", "Uploading")
        jobs.stopWatching()
        assertFalse(jobs.none)
        assertEquals(next, jobs.sending.value?.id)
    }

    @Test
    fun theRunningPrintIsStillWatchedWhenTheNextOneCouldNotBeSent() {
        val running = jobs.startWatching()
        val next = jobs.startSending("CC2", "Uploading")
        assertEquals(running, jobs.session)
        assertTrue(jobs.stopSending(next))
        assertFalse(jobs.none)
        assertEquals(running, jobs.session)
    }

    @Test
    fun aCancelledPrintThatEndsLateDoesNotTouchTheNextOne() {
        val cancelled = jobs.startSending("CC2", "Uploading")
        val next = jobs.startSending("K2", "Preparing")
        jobs.updateSending(cancelled, "Uploading 40%", 40)
        assertFalse(jobs.stopSending(cancelled))
        assertEquals(PrintServiceJobs.Sending(next, "K2", "Preparing"), jobs.sending.value)

        jobs.updateSending(next, "Uploading 10%", 10)
        assertEquals(PrintServiceJobs.Sending(next, "K2", "Uploading 10%", 10), jobs.sending.value)
    }

    @Test
    fun aLateStepOfAStartedPrintDoesNotBringItsSendingBack() {
        val print = jobs.startSending("CC2", "Uploading")
        jobs.startWatching()
        jobs.updateSending(print, "Starting print", null)
        assertNull(jobs.sending.value)
    }

    @Test
    fun everyPrintGetsItsOwnSessionAndARestoredOneKeepsIts() {
        jobs.ensureWatching()
        val restored = jobs.session
        assertNotEquals(0L, restored)
        jobs.ensureWatching()
        assertEquals(restored, jobs.session)
        assertNotEquals(restored, jobs.startWatching())
    }
}
