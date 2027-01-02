package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.cloud.PrinterDownload.Outcome

class PrinterDownloadTest {
    /** A printer and a clock that only moves while the app waits. */
    private inner class Printer(
        val answer: String? = null,
        /** The error of the first try, and what logging in again returns. */
        val firstAnswer: String? = answer,
        val reconnects: suspend Printer.() -> String? = { answer },
        /** What it says it is doing, asked after its first refusal. */
        val doing: suspend Printer.() -> Int? = { 1 },
        val onSend: Printer.() -> Unit = {},
        val fileArrivesAt: Long = Long.MAX_VALUE,
        val onTick: suspend Printer.() -> Unit = {},
    ) {
        var now = 0L
        val commands = mutableListOf<Int>()
        val progress = mutableListOf<Int?>()
        val lookups = mutableListOf<Long>()
        val download =
            PrinterDownload(
                taskId = "SN1",
                send = { method, params, _ ->
                    if (method != 1020) assertEquals("SN1", params.getString("taskID"))
                    commands += method
                    onSend()
                    if (method == 1058) null else if (commands.count { it == method } == 1) firstAnswer else answer
                },
                reconnect = { error ->
                    // An answer shows that the connection works.
                    if (error == busy) error else reconnects().also { assertEquals(firstAnswer, error) }
                },
                machineStatus = { doing() },
                fileArrived = {
                    lookups += now
                    now >= fileArrivesAt
                },
                onProgress = { progress += it },
                sleep = {
                    now += it
                    onTick()
                    yield()
                },
                clock = { now },
            )

        fun says(
            status: Int = 0,
            percent: Int? = null,
            taskId: String = "SN1",
        ) = download.onMessage(
            JSONObject().put("taskID", taskId).put("status", status).also { if (percent != null) it.put("progress", percent) },
        )

        fun run() = runBlocking { download.run("cube.gcode", "https://oss/cube", "md5") }

        fun start() = runBlocking { download.startPrint(JSONObject()) }
    }

    private val minute = 60_000L

    @Test
    fun `waits for as long as the printer reports progress`() {
        val printer = Printer(onTick = { if (now % (2 * minute) == 0L) says(percent = (now / (2 * minute)).toInt()) else if (now == 45 * minute + 500) says(status = 1) })
        assertEquals(Outcome.Done, printer.run())
        assertTrue(printer.now > 45 * minute)
        assertEquals(listOf(1057), printer.commands)
        assertEquals(listOf(null, 1, 2, 3), printer.progress.take(4))
    }

    @Test
    fun `gives up after three silent minutes`() {
        val printer = Printer(onTick = { if (now == minute) says(percent = 32) })
        assertEquals(Outcome.TimedOut, printer.run())
        assertEquals(4 * minute, printer.now)
        assertEquals(listOf(1057), printer.commands)
    }

    @Test
    fun `never gives up earlier than the old fixed limit`() {
        val printer = Printer(onTick = { if (now == 3 * minute) says(status = 1) })
        assertEquals(Outcome.Done, printer.run())
    }

    @Test
    fun `finds the file soon when the completed message is lost at 100 percent`() {
        val printer = Printer(fileArrivesAt = 30_000, onTick = { if (now == 30_000L) says(percent = 100) })
        assertEquals(Outcome.Done, printer.run())
        assertEquals(listOf(40_000L), printer.lookups)
    }

    @Test
    fun `finds the file when the connection drops halfway`() {
        val printer = Printer(fileArrivesAt = 95_000, onTick = { if (now == 20_000L) says(percent = 40) })
        assertEquals(Outcome.Done, printer.run())
        assertEquals(listOf(80_000L, 90_000L, 100_000L), printer.lookups)
    }

    @Test
    fun `does not look for the file while the printer reports`() {
        val printer = Printer(onTick = { if (now == 5 * minute) says(status = 1) else if (now % 5_000 == 0L) says(percent = 50) })
        assertEquals(Outcome.Done, printer.run())
        assertEquals(emptyList<Long>(), printer.lookups)
    }

    @Test
    fun `cancelling ends the wait and calls the download off`() {
        lateinit var printer: Printer
        var outcome: Outcome? = null
        val cancelled =
            runCatching {
                runBlocking {
                    coroutineScope {
                        val scope = this
                        printer = Printer(onTick = { if (now == 5_000L) scope.cancel() })
                        outcome = printer.download.run("cube.gcode", "https://oss/cube", "md5")
                    }
                }
            }.exceptionOrNull()
        assertTrue(cancelled is CancellationException)
        assertNull(outcome)
        assertEquals("a second for the printer's last words", 6_000L, printer.now)
        assertEquals(listOf(1057, 1058), printer.commands)
    }

    @Test
    fun `a refused request is not waited for`() {
        val printer = Printer(answer = "busy")
        assertEquals(Outcome.Refused("busy"), printer.run())
        assertEquals(0L, printer.now)
        assertEquals(listOf(1057), printer.commands)
    }

    private val lost = "printer response timed out"
    private val notConnected = "RTM ERROR: publish failed, error code: NOT_CONNECTED, reason: Perform operation failed due to RTM service is not connected."
    private val busy = CloudPrintManager.friendlyErrorCode(1009)

    @Test
    fun `a lost request is called off and sent again after a reconnect`() {
        val printer = Printer(firstAnswer = lost, onTick = { if (now == 5_000L) says(status = 1) })
        assertEquals(Outcome.Done, printer.run())
        assertEquals(listOf(1057, 1058, 1057), printer.commands)
    }

    @Test
    fun `the request is sent again only once`() {
        val printer = Printer(answer = lost, reconnects = { null })
        assertEquals(Outcome.Refused(lost), printer.run())
        assertEquals(listOf(1057, 1058, 1057), printer.commands)
    }

    @Test
    fun `without a connection the request fails with the reason`() {
        val printer = Printer(firstAnswer = lost, reconnects = { "no internet" })
        assertEquals(Outcome.Refused("no internet"), printer.run())
        assertEquals(listOf(1057), printer.commands)
    }

    @Test
    fun `what the printer says about the called-off download does not count`() {
        for (status in 1..3) {
            val printer = Printer(firstAnswer = lost, onTick = { if (now == 1_000L) says(status = status) else if (now == minute) says(status = 1) })
            assertEquals(Outcome.Done, printer.run())
            assertEquals(minute, printer.now)
        }
    }

    /** Runs [block] until one of the printer's callbacks cancels the print. */
    private fun cancelled(
        printer: CoroutineScope.() -> Printer,
        block: suspend PrinterDownload.() -> Unit = { run("cube.gcode", "https://oss/cube", "md5") },
    ): Printer {
        lateinit var used: Printer
        val end =
            runCatching {
                runBlocking {
                    coroutineScope {
                        used = printer()
                        used.download.block()
                    }
                }
            }.exceptionOrNull()
        assertTrue("$end", end is CancellationException)
        return used
    }

    @Test
    fun `cancelling during the reconnect calls the download off`() {
        val printer = cancelled({ Printer(firstAnswer = lost, reconnects = { cancel(); null }) })
        assertEquals(listOf(1057, 1058), printer.commands)
    }

    @Test
    fun `cancelling during a request calls the download off`() {
        val accepted = cancelled({ Printer(onSend = { cancel() }) })
        assertEquals(listOf(1057, 1058), accepted.commands)
        val lostTwice = cancelled({ Printer(answer = lost, reconnects = { null }, onSend = { if (commands.size == 3) cancel() }) })
        assertEquals(listOf(1057, 1058, 1057, 1058), lostTwice.commands)
    }

    @Test
    fun `cancelling a refused request leaves the printer's other download alone`() {
        val printer = cancelled({ Printer(answer = busy, onSend = { cancel() }) })
        assertEquals(listOf(1057), printer.commands)
    }

    @Test
    fun `an old download that keeps the printer busy is called off`() {
        val printer = Printer(answer = null, firstAnswer = busy, onTick = { if (now == 1_000L) says(status = 3) else if (now == minute) says(status = 1) })
        assertEquals(Outcome.Done, printer.run())
        assertEquals(listOf(1057, 1058, 1057), printer.commands)
        assertEquals("what it says about the old one does not count", minute, printer.now)
    }

    @Test
    fun `an old download can take a moment to end`() {
        val printer = Printer(answer = null, firstAnswer = busy, doing = { if (now < 3_000) 11 else 1 }, onTick = { if (now == 3_000L) says(status = 3) else if (now == 10_000L) says(status = 1) })
        assertEquals(Outcome.Done, printer.run())
        assertEquals(listOf(1057, 1058, 1057), printer.commands)
        assertEquals(10_000L, printer.now)
    }

    @Test
    fun `an old download that has stalled stays`() {
        val printer = Printer(answer = busy, doing = { 11 })
        assertEquals(Outcome.Busy(11), printer.run())
        assertEquals(listOf(1057, 1058), printer.commands)
        assertEquals(5_000L, printer.now)
    }

    @Test
    fun `a printer that does something else is busy`() {
        for (status in listOf(2, 5, 12, 15)) {
            val printer = Printer(answer = busy, doing = { status })
            assertEquals(Outcome.Busy(status), printer.run())
            assertEquals(listOf(1057, 1058), printer.commands)
        }
    }

    @Test
    fun `a printer that does not say what it is doing is asked once more`() {
        assertEquals(Outcome.Done, Printer(answer = null, firstAnswer = busy, doing = { null }, onTick = { says(status = 1) }).run())
        val printer = Printer(answer = busy, doing = { null })
        assertEquals(Outcome.Busy(null), printer.run())
        assertEquals(listOf(1057, 1058, 1057), printer.commands)
    }

    @Test
    fun `cancelling while an old download ends sends nothing more`() {
        val printer = cancelled({ Printer(answer = null, firstAnswer = busy, doing = { 11 }, onTick = { if (now == 2_000L) cancel() }) })
        assertEquals(listOf(1057, 1058, 1058), printer.commands)
    }

    @Test
    fun `a busy printer gets no second request after a long time in the background`() {
        val printer = Printer(answer = null, firstAnswer = busy, doing = { now += 60 * minute; 1 })
        assertEquals(Outcome.Busy(1), printer.run())
        assertEquals(listOf(1057, 1058), printer.commands)
    }

    @Test
    fun `the request is not sent again after a long time in the background`() {
        val printer = Printer(firstAnswer = lost, reconnects = { now += 60 * minute; null })
        assertEquals(Outcome.Refused(lost), printer.run())
        assertEquals(listOf(1057, 1058), printer.commands)
    }

    @Test
    fun `starts the print`() {
        val printer = Printer()
        assertNull(printer.start())
        assertEquals(listOf(1020), printer.commands)
    }

    @Test
    fun `a lost start is sent again after a reconnect`() {
        val printer = Printer(firstAnswer = lost)
        assertNull(printer.start())
        assertEquals(listOf(1020, 1020), printer.commands)
    }

    @Test
    fun `a printer that is busy at the second start got the first one`() {
        for (firstAnswer in listOf(lost, "publish timed out", "RTM ERROR: publish failed, error code: CHANNEL_PUBLISH_MESSAGE_TIMEOUT, reason: Publish message timeout.")) {
            val printer = Printer(answer = busy, firstAnswer = firstAnswer, reconnects = { null })
            assertNull(printer.start())
            assertEquals(listOf(1020, 1020), printer.commands)
        }
    }

    @Test
    fun `a printer that is busy after a start that never left is refusing`() {
        assertEquals(busy, Printer(answer = busy, firstAnswer = notConnected, reconnects = { null }).start())
    }

    @Test
    fun `a refused start is reported`() {
        assertEquals(busy, Printer(answer = busy).start())
        assertEquals("no filament", Printer(answer = "no filament", firstAnswer = lost, reconnects = { null }).start())
        assertEquals("no internet", Printer(firstAnswer = lost, reconnects = { "no internet" }).start())
    }

    @Test
    fun `the start is not sent again once the first print could be over`() {
        val printer = Printer(firstAnswer = lost, reconnects = { now += 2 * minute; null })
        assertEquals(lost, printer.start())
        assertEquals(listOf(1020), printer.commands)
    }

    @Test
    fun `cancelling during the reconnect does not start the print again`() {
        val printer = cancelled({ Printer(firstAnswer = lost, reconnects = { cancel(); null }) }) { startPrint(JSONObject()) }
        assertEquals(listOf(1020), printer.commands)
    }

    @Test
    fun `a failed or cancelled download is reported at once`() {
        for (status in 2..3) {
            val printer = Printer(onTick = { if (now == 7_000L) says(status = status) })
            assertEquals(Outcome.Failed(status), printer.run())
            assertEquals(7_000L, printer.now)
        }
    }

    @Test
    fun `a download that is over before the wait starts counts`() {
        val printer = Printer()
        printer.says(status = 1, percent = 100)
        printer.says(status = 0, percent = 99)
        assertEquals(Outcome.Done, printer.run())
        assertEquals(0L, printer.now)
    }

    @Test
    fun `another task's messages are ignored`() {
        val printer = Printer(onTick = { says(status = 1, taskId = "SN2") })
        assertEquals(Outcome.TimedOut, printer.run())
        assertEquals(3 * minute, printer.now)
    }

    @Test
    fun `an unknown status counts as in progress`() {
        val printer = Printer(onTick = { if (now == 2 * minute) says(status = 7) else if (now == 4 * minute) says(status = 1) })
        assertEquals(Outcome.Done, printer.run())
    }

    @Test
    fun `looks for the file right after the app was frozen in the background`() {
        val printer = Printer(fileArrivesAt = 2 * minute, onTick = { if (now == 10_000L) now += 5 * minute })
        assertEquals(Outcome.Done, printer.run())
        assertEquals(listOf(10_000L + 5 * minute), printer.lookups)
    }

    @Test
    fun `a download still running after a long time in the background goes on`() {
        val printer =
            Printer(onTick = {
                if (now == 10_000L) now += 60 * minute
                if (now == 61 * minute) says(percent = 80)
                if (now == 62 * minute) says(status = 1)
            })
        assertEquals(Outcome.Done, printer.run())
    }

    @Test
    fun `no print starts by itself after a long time in the background`() {
        val found = Printer(fileArrivesAt = 2 * minute, onTick = { if (now == 10_000L) now += 60 * minute })
        assertEquals(Outcome.TimedOut, found.run())
        val told = Printer(onTick = { if (now == 10_000L) { now += 60 * minute; says(status = 1) } })
        assertEquals(Outcome.TimedOut, told.run())
    }
}
