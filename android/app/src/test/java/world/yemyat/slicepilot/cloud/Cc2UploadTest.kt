package world.yemyat.slicepilot.cloud

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URLDecoder
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

class Cc2UploadTest {
    private val gcode = ByteArray(3_000_000) { (it * 31 % 251).toByte() }

    private fun upload(
        printer: Printer,
        name: String = "part.gcode",
        onStatus: (String) -> Unit = {},
    ): Cc2Upload.Problem? = runBlocking { withTimeout(20_000) { send(printer, name, onStatus) } }

    private suspend fun send(
        printer: Printer,
        name: String = "part.gcode",
        onStatus: (String) -> Unit = {},
    ): Cc2Upload.Problem? {
        val dir = File.createTempFile("cc2", "").apply { delete(); mkdirs() }
        try {
            val file = File(dir, name).apply { writeBytes(gcode) }
            return Cc2Upload.send("127.0.0.1", file, "123456", printer.port, longArrayOf(0, 10, 10), onStatus)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun theWholeFileGoesOverOneConnection() =
        Printer().use { printer ->
            val shown = mutableListOf<String>()
            assertNull(upload(printer, "Tom’s 100% box.gcode") { shown += it })
            assertArrayEquals(gcode, printer.files["Tom’s 100% box.gcode"])
            assertEquals(1, printer.connections)
            assertEquals(256 * 1024, printer.pieces.first())
            assertEquals(AppStrings.get(R.string.lan_status_uploading_percent, 100), shown.last())
        }

    @Test
    fun aLostAnswerStartsOverFromTheBeginning() =
        Printer(loseAnswerOfPiece = 2).use { printer ->
            assertNull(upload(printer))
            assertArrayEquals(gcode, printer.files["part.gcode"])
            assertEquals(2, printer.connections)
        }

    @Test
    fun aDamagedUploadIsNoticedAlthoughThePrinterAnswersOk() =
        Printer(answers = { piece, _ -> if (piece == 2) 200 to """{"error_code":9004}""" else null }).use { printer ->
            val problem = upload(printer)!!
            assertEquals(3, printer.connections)
            assertTrue(problem.reason, problem.reason.contains("9004"))
        }

    @Test
    fun aBusyPrinterIsAskedOnlyOnce() =
        Printer(answers = { _, _ -> 400 to "" }).use { printer ->
            assertEquals(AppStrings.get(R.string.lan_err_printer_busy), upload(printer)!!.message)
            assertEquals(1, printer.connections)
        }

    @Test
    fun aRefusedAccessCodeIsAskedOnlyOnce() =
        Printer(answers = { _, _ -> 401 to "" }).use { printer ->
            assertEquals(LanPrintManager.ACCESS_CODE_REJECTED_MESSAGE, upload(printer)!!.message)
            assertEquals(1, printer.connections)
        }

    @Test
    fun aSlowConnectionStartsOverAndThenSaysSo() =
        Printer(answers = { _, _ -> 408 to "" }).use { printer ->
            assertEquals(AppStrings.get(R.string.lan_err_wifi_too_slow), upload(printer)!!.message)
            assertEquals(3, printer.connections)
        }

    @Test
    fun tooManyUnfinishedUploadsAreWaitedFor() =
        Printer(answers = { _, connection -> if (connection < 3) 429 to "" else null }).use { printer ->
            assertNull(upload(printer))
            assertArrayEquals(gcode, printer.files["part.gcode"])
        }

    @Test
    fun nobodyThereIsToldWithTheAddress() {
        val port = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
        val file = File.createTempFile("cc2", ".gcode").apply { writeBytes(gcode) }
        val problem = runBlocking { Cc2Upload.send("127.0.0.1", file, "123456", port, longArrayOf(0)) {} }
        file.delete()
        assertEquals(AppStrings.get(R.string.lan_err_unreachable_wifi, "127.0.0.1"), problem!!.message)
    }

    @Test
    fun cancellingEndsAnUploadThePrinterDoesNotAnswer() {
        val reached = CountDownLatch(1)
        val never = CountDownLatch(1)
        Printer(answers = { _, _ -> reached.countDown(); never.await(); null }).use { printer ->
            runBlocking {
                val print = launch(Dispatchers.IO) { send(printer) }
                assertTrue(reached.await(10, TimeUnit.SECONDS))
                withTimeout(2_000) { print.cancelAndJoin() }
            }
            never.countDown()
        }
    }

    @Test
    fun piecesTakeAboutASecond() {
        assertEquals(80_000, Cc2Upload.pieceSize(160_000, 2.0))
        assertEquals("never less than 64 KB", 64 * 1024, Cc2Upload.pieceSize(256 * 1024, 30.0))
        assertEquals("never more than 1 MB", 1024 * 1024, Cc2Upload.pieceSize(256 * 1024, 0.0))
    }

    @Test
    fun namesAreCodedLikeElegoosWebClientDoes() {
        assertEquals("plain name (1).gcode", Cc2Upload.fileNameHeader("plain name (1).gcode"))
        assertEquals("%20100%25 %D0%AF.gcode", Cc2Upload.fileNameHeader(" 100% Я.gcode"))
    }

    /** Takes uploads like the real one: each belongs to its connection and has to come in order. */
    private class Printer(
        private val loseAnswerOfPiece: Int = 0,
        /** Another answer than the usual one to a piece (1, 2, …) of a connection (1, 2, …). */
        private val answers: (piece: Int, connection: Int) -> Pair<Int, String>? = { _, _ -> null },
    ) : Closeable {
        private val socket = ServerSocket(0, 5, InetAddress.getByName("127.0.0.1"))
        val port: Int get() = socket.localPort
        val files: MutableMap<String, ByteArray> = Collections.synchronizedMap(mutableMapOf())
        val pieces: MutableList<Int> = Collections.synchronizedList(mutableListOf())

        @Volatile var connections = 0

        init {
            thread(isDaemon = true) {
                try {
                    while (true) {
                        val client = socket.accept()
                        val connection = ++connections
                        thread(isDaemon = true) { client.use { serve(it, connection) } }
                    }
                } catch (_: IOException) {
                }
            }
        }

        private fun serve(
            client: Socket,
            connection: Int,
        ) {
            val input = client.getInputStream().buffered()
            val got = ByteArrayOutputStream()
            var piece = 0
            try {
                while (true) {
                    val head = generateSequence { input.line() }.takeWhile { it.isNotEmpty() }.toList()
                    if (head.isEmpty()) return
                    val fields = head.drop(1).associate { it.substringBefore(':').lowercase() to it.substringAfter(':').trim() }
                    val body = ByteArray(fields.getValue("content-length").toInt())
                    java.io.DataInputStream(input).readFully(body)
                    piece++
                    pieces += body.size
                    val (from, total) = Regex("""bytes (\d+)-\d+/(\d+)""").find(fields.getValue("content-range"))!!.destructured
                    val answer =
                        answers(piece, connection) ?: if (from.toInt() != got.size()) {
                            200 to """{"error_code":9000}"""
                        } else {
                            got.write(body)
                            if (got.size() == total.toInt()) files[URLDecoder.decode(fields.getValue("x-file-name"), "UTF-8")] = got.toByteArray()
                            200 to """{"error_code":0}"""
                        }
                    if (piece == loseAnswerOfPiece && connection == 1) return
                    client.getOutputStream().write("HTTP/1.1 ${answer.first} X\r\nContent-Length: ${answer.second.length}\r\n\r\n${answer.second}".toByteArray())
                }
            } catch (_: IOException) {
            }
        }

        private fun InputStream.line(): String? {
            val bytes = ByteArrayOutputStream()
            while (true) {
                val c = read()
                if (c < 0) return if (bytes.size() == 0) null else bytes.toString("UTF-8")
                if (c == '\n'.code) return bytes.toString("UTF-8").trimEnd('\r')
                bytes.write(c)
            }
        }

        override fun close() = socket.close()
    }
}
