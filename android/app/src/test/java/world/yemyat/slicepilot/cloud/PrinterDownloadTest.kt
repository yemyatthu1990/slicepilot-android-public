package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.CancellationException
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
                    assertEquals("SN1", params.getString("taskID"))
                    commands += method
                    if (method == 1057) answer else null
                },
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
        assertEquals(5_000L, printer.now)
        assertEquals(listOf(1057, 1058), printer.commands)
    }

    @Test
    fun `a refused request is not waited for`() {
        val printer = Printer(answer = "busy")
        assertEquals(Outcome.Refused("busy"), printer.run())
        assertEquals(0L, printer.now)
        assertEquals(listOf(1057), printer.commands)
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
