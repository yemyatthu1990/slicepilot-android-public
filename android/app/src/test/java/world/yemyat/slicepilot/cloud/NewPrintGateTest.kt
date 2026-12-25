package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NewPrintGateTest {
    private var now = 1_000L

    private fun gate(justStarted: Boolean) = NewPrintGate(justStarted) { now }

    /** The latch is shared by all monitors, so don't leave it open for the next test. */
    @After
    fun closeLatch() {
        gate(justStarted = false)
    }

    @Test
    fun holdsBackTheEndOfThePrintBefore() {
        val gate = gate(justStarted = true)
        assertFalse(gate.accepts(PrintJobState.COMPLETED))
        assertTrue(gate.accepts(PrintJobState.CONNECTING))
        assertTrue(gate.accepts(PrintJobState.IDLE))
        assertFalse(gate.accepts(PrintJobState.STOPPED))
        assertTrue(gate.accepts(PrintJobState.PRINTING))
        assertTrue(gate.accepts(PrintJobState.COMPLETED))
    }

    @Test
    fun endStateCountsWhenThePrintNeverShowsUp() {
        val gate = gate(justStarted = true)
        now += 29_999
        assertFalse(gate.accepts(PrintJobState.ERROR))
        now += 1
        assertTrue(gate.accepts(PrintJobState.ERROR))
    }

    @Test
    fun awaitComesBackForAStateThatIsReportedOnlyOnce() =
        runBlocking {
            val gate = NewPrintGate(justStarted = true, holdMs = 50) { System.nanoTime() / 1_000_000 }
            assertFalse(gate.accepts(PrintJobState.ERROR))
            withTimeout(5_000) { gate.await(PrintJobState.ERROR) }
            assertFalse(NewPrintGate.awaitingNewPrint)
        }

    @Test
    fun aPrintThatWasAlreadyRunningMayEndAtOnce() {
        assertTrue(gate(justStarted = false).accepts(PrintJobState.COMPLETED))
    }

    @Test
    fun monitorsLeaveTheOldEndStateOnlyForANewPrint() {
        val gate = gate(justStarted = true)
        assertEquals(
            PrintJobState.PRINTING,
            LanPrintMonitor.latchState(PrintJobState.PRINTING, PrintJobState.COMPLETED),
        )
        gate.accepts(PrintJobState.PRINTING)
        assertEquals(
            PrintJobState.COMPLETED,
            LanPrintMonitor.latchState(PrintJobState.PRINTING, PrintJobState.COMPLETED),
        )
    }
}
