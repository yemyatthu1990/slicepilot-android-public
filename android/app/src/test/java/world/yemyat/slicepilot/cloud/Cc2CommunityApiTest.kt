package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.concurrent.thread

class Cc2CommunityApiTest {
    /** The web service of the community firmware, as far as the app uses it. */
    private class Printer : AutoCloseable {
        @Volatile var info: Pair<Int, String> = 200 to INFO
        @Volatile var objects = """[{"name":"BOX.STL_ID_0_COPY_0","center":"[60.5,114.082]","polygon":"[[50,104],[71,104],[71,124]]"},""" +
            """{"name":"LID_ID_1_COPY_0","center":"[185.813,114.082]"}]"""
        @Volatile var excluded = "null"
        @Volatile var objectsCode = 200
        @Volatile var controlCode = 202
        @Volatile var obeys = true

        /** A filament change is under way: a command that was taken waits for its end, and the next ones are turned away. */
        @Volatile var changing = false
        @Volatile private var waiting: String? = null

        fun endChange() {
            changing = false
            waiting?.let { excluded = "[\"$it\"]" }
        }

        fun beginChange(command: String?) {
            waiting = command
            changing = true
        }

        val requests = CopyOnWriteArrayList<String>()
        private val server = ServerSocket(0, 20, InetAddress.getByName("127.0.0.1"))
        val port get() = server.localPort

        init {
            thread(isDaemon = true) {
                while (!server.isClosed) {
                    val socket = runCatching { server.accept() }.getOrNull() ?: break
                    socket.use {
                        val input = it.getInputStream()
                        val head = StringBuilder()
                        while (!head.endsWith("\r\n\r\n")) head.append(input.read().also { b -> if (b < 0) return@use }.toChar())
                        val length = Regex("(?i)content-length: (\\d+)").find(head)?.groupValues?.get(1)?.toInt() ?: 0
                        val body = String(input.readNBytes(length))
                        requests += "$head$body"
                        val (code, reply) = answer(head.toString(), body)
                        val bytes = reply.toByteArray()
                        it.getOutputStream().write("HTTP/1.1 $code X\r\nContent-Length: ${bytes.size}\r\nConnection: close\r\n\r\n".toByteArray() + bytes)
                    }
                }
            }
        }

        private fun answer(
            head: String,
            body: String,
        ): Pair<Int, String> =
            when {
                head.startsWith("GET /api/v1/system/info ") -> info
                head.startsWith("GET /api/exclude-objects ") ->
                    objectsCode to
                        """{"id":203,"result":{"status":{"exclude_object":{"objects":$objects,"excluded_objects":$excluded,"current_object":""}}}}"""
                head.startsWith("POST /api/control ") && changing ->
                    if (waiting == null) {
                        waiting = body.removePrefix("object:exclude:")
                        202 to "{\"accepted\":true}"
                    } else {
                        409 to "{\"accepted\":false,\"error\":\"Another command is running\"}"
                    }
                head.startsWith("POST /api/control ") -> {
                    if (controlCode == 202 && obeys) excluded = "[\"${body.removePrefix("object:exclude:")}\"]"
                    controlCode to "{}"
                }
                else -> 404 to "Not found"
            }

        override fun close() = server.close()
    }

    private val printer = Printer()
    private val api = Cc2CommunityApi(printer.port)

    @After
    fun closePrinter() = printer.close()

    @Test
    fun recognisesOnlyFirmwareThatCanSkipObjects() {
        assertEquals(true, api.canSkipObjects("127.0.0.1"))
        val others =
            listOf(
                404 to "Not found",
                200 to "<html></html>",
                200 to INFO.replace("cc2-community", "something-else"),
                200 to INFO.replace("\"api_version\":1", "\"api_version\":2"),
                200 to INFO.replace("\"object_exclusion\":true", "\"object_exclusion\":false"),
                200 to """{"platform":"cc2-community","api_version":1}""",
            )
        for (other in others) {
            printer.info = other
            assertEquals("$other", false, api.canSkipObjects("127.0.0.1"))
        }
    }

    @Test
    fun aPrinterWithoutTheServiceIsUnknownNotAnError() {
        printer.close()
        assertNull(api.canSkipObjects("127.0.0.1"))
        assertNull(api.objects("127.0.0.1"))
        assertEquals(Cc2CommunityApi.SkipReply.NO_ANSWER, api.skipObject("127.0.0.1", "A"))
        assertNull(api.canSkipObjects("not an address"))
    }

    @Test
    fun readsPositionsThatAreWrittenAsText() {
        val now = api.objects("127.0.0.1")!!
        assertEquals(listOf("BOX.STL_ID_0_COPY_0", "LID_ID_1_COPY_0"), now.objects.map { it.name })
        assertEquals(60.5f to 114.082f, now.objects[0].center)
        assertEquals(listOf(50f to 104f, 71f to 104f, 71f to 124f), now.objects[0].polygon)
        assertTrue(now.objects[1].polygon.isEmpty())
        assertTrue(now.excluded.isEmpty())
        assertNull(now.current)
    }

    @Test
    fun readsPositionsAsListsAndLeavesOutBrokenOnes() {
        printer.objects = """[{"name":"A","center":[1,2]},{"name":"B","center":"[1,"},{"name":"C","center":"nonsense"},{"name":"D","center":"[1]"},{"name":"E"}]"""
        assertEquals(listOf(1f to 2f, null, null, null, null), api.objects("127.0.0.1")!!.objects.map { it.center })
    }

    @Test
    fun leavesOutObjectsWithTheSameName() {
        printer.objects = """[{"name":"A"},{"name":"B"},{"name":"A"}]"""
        assertEquals(listOf("B"), api.objects("127.0.0.1")!!.objects.map { it.name })
    }

    @Test
    fun noListWhileThePrinterCannotTell() {
        printer.objectsCode = 503
        assertNull(api.objects("127.0.0.1"))
    }

    @Test
    fun sendsTheCommandTheWayTheFirmwareAcceptsIt() {
        assertEquals(Cc2CommunityApi.SkipReply.ACCEPTED, api.skipObject("127.0.0.1", "Bücher (2).STL_ID_0"))
        val request = String(printer.requests.single().toByteArray())
        assertTrue(request, request.startsWith("POST /api/control HTTP/1.1\r\n"))
        assertTrue(request, request.contains("\r\nX-CC2-Request: 1\r\n"))
        assertTrue(request, request.contains("\r\nHost: 127.0.0.1:${printer.port}\r\n"))
        assertFalse(request, request.contains("Transfer-Encoding", ignoreCase = true))
        assertFalse(request, request.contains("Origin:", ignoreCase = true))
        assertTrue(request, request.endsWith("\r\n\r\nobject:exclude:Bücher (2).STL_ID_0"))
        for (code in listOf(403, 409, 404, 302)) {
            printer.controlCode = code
            assertEquals("$code", Cc2CommunityApi.SkipReply.REFUSED, api.skipObject("127.0.0.1", "A"))
        }
    }

    // The live monitor, with the printer's MQTT messages handed to it.

    private val monitor = LanPrintMonitor(api).apply { skipCheckEveryMs = 100 }

    @After
    fun closeMonitor() = monitor.shutdown()

    private fun report(
        state: String,
        file: String = "a.gcode",
    ) = monitor.handlePayload("""{"method":6000,"result":{"print_status":{"state":"$state","filename":"$file"}}}""")

    private suspend fun await(what: (PrintStatus) -> Boolean) =
        withTimeout(9_000) { monitor.status.first { it != null && what(it) }!! }

    /** Nothing answers on the MQTT port here, but the monitor keeps the address. */
    private suspend fun connect() {
        monitor.start("127.0.0.1", "SN1", "")
        monitor.watchObjects("127.0.0.1", "SN1")
    }

    @Test
    fun skipsAPartAndWaitsForThePrinterToConfirmIt() =
        runBlocking {
            connect()
            report("printing")
            assertTrue(await { it.objects.size == 2 }.canExcludeObjects)
            assertEquals(LanPrintMonitor.SkipResult.SKIPPED, monitor.skipObject("LID_ID_1_COPY_0"))
            assertEquals(setOf("LID_ID_1_COPY_0"), monitor.status.value!!.excludedObjects)
            // The printer's own messages don't carry the objects and must not wipe them.
            report("printing")
            assertEquals(setOf("LID_ID_1_COPY_0"), monitor.status.value!!.excludedObjects)
        }

    @Test
    fun waitsForTheEndOfAFilamentChange() =
        runBlocking {
            connect()
            report("printing")
            await { it.objects.size == 2 }
            printer.beginChange(null)
            val skip = async { monitor.skipObject("LID_ID_1_COPY_0") }
            // Longer than it waits for a printer that doesn't answer.
            delay(1_500)
            assertFalse(skip.isCompleted)
            printer.endChange()
            assertEquals(LanPrintMonitor.SkipResult.SKIPPED, withTimeout(3_000) { skip.await() })
            assertEquals(1, printer.requests.count { it.startsWith("POST ") })
        }

    @Test
    fun asksAgainWhenThePrinterWasBusyWithAnotherCommand() =
        runBlocking {
            connect()
            report("printing")
            await { it.objects.size == 2 }
            printer.beginChange("BOX.STL_ID_0_COPY_0")
            val skip = async { monitor.skipObject("LID_ID_1_COPY_0") }
            delay(1_500)
            assertFalse(skip.isCompleted)
            printer.endChange()
            assertEquals(LanPrintMonitor.SkipResult.SKIPPED, withTimeout(3_000) { skip.await() })
        }

    @Test
    fun stopsWaitingWhenThePrintEnds() =
        runBlocking {
            for (end in listOf("complete" to "a.gcode", "printing" to "b.gcode")) {
                connect()
                report("printing")
                await { it.objects.size == 2 }
                printer.beginChange("BOX.STL_ID_0_COPY_0")
                val skip = async { monitor.skipObject("LID_ID_1_COPY_0") }
                delay(500)
                report(end.first, end.second)
                assertEquals("$end", LanPrintMonitor.SkipResult.NOT_CONFIRMED, withTimeout(3_000) { skip.await() })
                val asked = printer.requests.count { it.startsWith("POST ") }
                delay(500)
                assertEquals("$end", asked, printer.requests.count { it.startsWith("POST ") })
            }
        }

    @Test
    fun aRefusedPartIsNotShownAsSkipped() =
        runBlocking {
            connect()
            report("printing")
            await { it.objects.size == 2 }
            printer.controlCode = 409
            assertEquals(LanPrintMonitor.SkipResult.REFUSED, monitor.skipObject("LID_ID_1_COPY_0"))
            printer.controlCode = 202
            printer.obeys = false
            monitor.skipCheckEveryMs = 5
            assertEquals(LanPrintMonitor.SkipResult.NOT_CONFIRMED, monitor.skipObject("LID_ID_1_COPY_0"))
            assertTrue(monitor.status.value!!.excludedObjects.isEmpty())
        }

    @Test
    fun theNextPrintStartsWithItsOwnParts() =
        runBlocking {
            connect()
            report("printing")
            await { it.objects.size == 2 }
            monitor.skipObject("LID_ID_1_COPY_0")
            report("complete")
            await { it.objects.isEmpty() && it.excludedObjects.isEmpty() }
            report("standby")
            printer.objects = """[{"name":"X"},{"name":"Y"},{"name":"Z"}]"""
            printer.excluded = "[]"
            report("printing", "b.gcode")
            assertEquals(listOf("X", "Y", "Z"), await { it.objects.isNotEmpty() }.objects.map { it.name })
        }

    @Test
    fun elegoosOwnFirmwareIsOnlyAskedWhatItIs() =
        runBlocking {
            printer.info = 404 to "Not found"
            connect()
            report("printing")
            assertNull(withTimeoutOrNull(2_000) { monitor.status.first { it!!.objects.isNotEmpty() } })
            assertFalse(monitor.runsCommunityFirmware("SN1"))
            assertFalse(monitor.supportsExcludeObject)
            assertEquals(LanPrintMonitor.SkipResult.REFUSED, monitor.skipObject("A"))
            assertTrue(printer.requests.toString(), printer.requests.all { it.startsWith("GET /api/v1/system/info ") })
            assertTrue(printer.requests.size <= 2)
        }

    @Test
    fun remembersTheFirmwareForFilesSlicedLater() =
        runBlocking {
            connect()
            withTimeout(5_000) { while (!monitor.runsCommunityFirmware("SN1")) delay(20) }
            monitor.shutdown()
            assertTrue(monitor.runsCommunityFirmware("SN1"))
            assertFalse(monitor.runsCommunityFirmware("SN2"))
            assertFalse(monitor.runsCommunityFirmware(""))
        }

    private companion object {
        const val INFO =
            """{"platform":"cc2-community","api_version":1,"printer_uuid":"x","services":{"cc2_control":8081,"moonraker_compat":7125},""" +
                """"capabilities":{"mqtt":true,"object_exclusion":true},"runtime":{"mqtt_connected":true}}"""
    }
}
