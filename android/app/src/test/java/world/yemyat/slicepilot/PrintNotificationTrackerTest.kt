package world.yemyat.slicepilot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import world.yemyat.slicepilot.PrintNotificationTracker.Action
import world.yemyat.slicepilot.cloud.PrintJobState
import world.yemyat.slicepilot.cloud.PrintStatus

class PrintNotificationTrackerTest {

    @Test
    fun printingToIdleFinishesSessionAndNeverResurrectsOnCoolingTicks() {
        val tracker = PrintNotificationTracker()
        tracker.begin(justStarted = true, nowMs = 0L)

        // Active print updates once; temperature-only ticks with identical progress are ignored.
        val printing = PrintStatus(
            state = PrintJobState.PRINTING,
            progress = 99,
            currentLayer = 240,
            totalLayer = 240,
            remainingSec = 60,
            nozzleTemp = 215f,
            live = true,
        )
        assertEquals(Action.Update, tracker.onStatus("Centauri Carbon 2", printing, 10_000L))
        assertEquals(
            Action.Ignore,
            tracker.onStatus("Centauri Carbon 2", printing.copy(nozzleTemp = 214.5f), 11_000L),
        )

        // Printer finishes and jumps straight to IDLE (missed COMPLETED frame).
        val idleCooling1 = PrintStatus(state = PrintJobState.IDLE, nozzleTemp = 190f, live = true)
        assertEquals(
            Action.Finish("Print completed"),
            tracker.onStatus("Centauri Carbon 2", idleCooling1, 15_000L),
        )

        // Subsequent cooling / poll ticks must NOT re-post any notification.
        assertEquals(
            Action.Ignore,
            tracker.onStatus("Centauri Carbon 2", idleCooling1.copy(nozzleTemp = 170f), 20_000L),
        )
        assertEquals(
            Action.Ignore,
            tracker.onStatus("Centauri Carbon 2", idleCooling1.copy(nozzleTemp = 150f), 30_000L),
        )
    }

    @Test
    fun stoppingToIdleFinishesAsStopped() {
        val tracker = PrintNotificationTracker()
        tracker.begin(justStarted = true, nowMs = 0L)

        assertEquals(
            Action.Update,
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.STOPPING, live = true), 5_000L),
        )
        assertEquals(
            Action.Finish("Print stopped"),
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.IDLE, live = true), 7_000L),
        )
    }

    @Test
    fun terminalStateFinishesDirectlyWithoutExtraUpdate() {
        val tracker = PrintNotificationTracker()
        tracker.begin(justStarted = true, nowMs = 0L)

        assertEquals(
            Action.Update,
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.PRINTING, progress = 50, live = true), 2_000L),
        )
        assertEquals(
            Action.Finish("Print completed"),
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.COMPLETED, progress = 100, live = true), 5_000L),
        )
        assertEquals(
            Action.Ignore,
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.COMPLETED, progress = 100, live = true), 6_000L),
        )
    }

    @Test
    fun restoredSessionSeeingIdleClearsWithoutPostingStartingPrint() {
        val tracker = PrintNotificationTracker()
        tracker.begin(justStarted = false, nowMs = 0L)

        // CONNECTING on restore does not flash a notification.
        assertEquals(
            Action.Ignore,
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.CONNECTING, live = false), 500L),
        )
        // Printer is already IDLE: clear session quietly.
        assertEquals(
            Action.Clear,
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.IDLE, live = true), 1_000L),
        )
        assertEquals(
            Action.Ignore,
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.IDLE, nozzleTemp = 30f, live = true), 2_000L),
        )
    }

    @Test
    fun freshStartToleratesBriefIdleThenClearsIfNeverStarts() {
        val tracker = PrintNotificationTracker(graceMs = 45_000L)
        tracker.begin(justStarted = true, nowMs = 1_000L)

        // Printer still reports IDLE briefly right after start command.
        assertEquals(
            Action.Ignore,
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.IDLE, live = true), 5_000L),
        )
        // If it stays IDLE past the startup grace window, clear instead of hanging forever.
        assertEquals(
            Action.Clear,
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.IDLE, live = true), 50_000L),
        )
    }

    @Test
    fun transientReconnectDoesNotRegressActivePrintToStarting() {
        val tracker = PrintNotificationTracker()
        tracker.begin(justStarted = true, nowMs = 0L)

        assertEquals(
            Action.Update,
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.PRINTING, progress = 40, live = true), 5_000L),
        )
        assertEquals(
            Action.Ignore,
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.CONNECTING, live = false), 8_000L),
        )
    }

    @Test
    fun withoutNewsTheOldPercentageGoesUntilThePrinterAnswersAgain() {
        val tracker = PrintNotificationTracker()
        tracker.begin(justStarted = true, nowMs = 0L)
        val printing = PrintStatus(state = PrintJobState.PRINTING, progress = 2, remainingSec = 600, live = true)
        assertEquals(Action.Update, tracker.onStatus("CC2", printing, 10_000L))

        assertEquals("a slow layer is no silence", Action.Ignore, tracker.onSilence(10_000L + 4 * MINUTE))
        assertEquals(Action.Update, tracker.onSilence(10_000L + 5 * MINUTE))
        assertEquals("said once is enough", Action.Ignore, tracker.onSilence(10_000L + 6 * MINUTE))
        // The monitor starting over is not the printer answering.
        assertEquals(Action.Ignore, tracker.onStatus("CC2", PrintStatus(), 7 * MINUTE))

        assertEquals("also with nothing new to tell", Action.Update, tracker.onStatus("CC2", printing, 8 * MINUTE))
        assertEquals(Action.Ignore, tracker.onSilence(9 * MINUTE))
        assertEquals(
            Action.Finish("Print completed"),
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.IDLE, live = true), 60 * MINUTE),
        )
    }

    @Test
    fun aPhoneThatComesHomeHoursLaterStillTellsHowThePrintWent() {
        val tracker = PrintNotificationTracker()
        tracker.begin(justStarted = true, nowMs = 0L)
        tracker.onStatus("CC2", PrintStatus(state = PrintJobState.PRINTING, progress = 30, remainingSec = 7200, live = true), 0L)
        for (minute in 1L..9 * 60L) assertFalse(tracker.onSilence(minute * MINUTE) == Action.Clear)
        assertEquals(
            Action.Finish("Print completed"),
            tracker.onStatus("CC2", PrintStatus(state = PrintJobState.COMPLETED, live = true), 9 * 60 * MINUTE),
        )
    }

    @Test
    fun aPrinterThatNeverAnswersAgainIsGivenUpLongAfterThePrintMustHaveEnded() {
        val tracker = PrintNotificationTracker()
        tracker.begin(justStarted = true, nowMs = 0L)
        tracker.onStatus("CC2", PrintStatus(state = PrintJobState.PRINTING, progress = 30, remainingSec = 7200, live = true), 0L)
        val hour = 60 * MINUTE
        assertEquals(Action.Update, tracker.onSilence(13 * hour))
        assertEquals(Action.Clear, tracker.onSilence(14 * hour))
        assertEquals("and only once", Action.Ignore, tracker.onSilence(15 * hour))

        // One that never answered at all, not even once.
        tracker.begin(justStarted = true, nowMs = 0L)
        assertEquals(Action.Ignore, tracker.onSilence(11 * hour))
        assertEquals(Action.Clear, tracker.onSilence(12 * hour))
    }

    @Test
    fun aPausedPrintHasNothingNewToTell() {
        val tracker = PrintNotificationTracker()
        tracker.begin(justStarted = true, nowMs = 0L)
        tracker.onStatus("CC2", PrintStatus(state = PrintJobState.PAUSED, progress = 40, remainingSec = 600, live = true), 0L)
        assertEquals(Action.Ignore, tracker.onSilence(60 * MINUTE))
    }

    @Test
    fun aRestoredSessionPostsNothingWhileThePrinterIsOff() {
        val tracker = PrintNotificationTracker()
        tracker.begin(justStarted = false, nowMs = 0L)
        assertEquals(Action.Ignore, tracker.onSilence(60 * MINUTE))
    }

    @Test
    fun formatBodyNeverMapsIdleToStartingPrint() {
        val idleBody = PrintForegroundService.formatBody(PrintJobState.IDLE.name, 0, 0, 0, -1)
        assertEquals("Printer idle", idleBody)
        assertFalse(idleBody.contains("Starting", ignoreCase = true))

        val connectingBody = PrintForegroundService.formatBody(PrintJobState.CONNECTING.name, 0, 0, 0, -1)
        assertEquals("Connecting to printer…", connectingBody)
    }

    private companion object {
        const val MINUTE = 60_000L
    }
}
