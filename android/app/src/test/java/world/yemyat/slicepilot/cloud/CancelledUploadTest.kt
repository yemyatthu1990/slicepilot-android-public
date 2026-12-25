package world.yemyat.slicepilot.cloud

import android.content.ContextWrapper
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertTrue
import org.junit.Test

/** These printers start a file as soon as they have it, so a cancelled print must not get there whole. */
class CancelledUploadTest {
    @Test
    fun klipper() = cancelDuringUpload(PrinterProtocol.MOONRAKER)

    @Test
    fun octoPrint() = cancelDuringUpload(PrinterProtocol.OCTOPRINT)

    @Test
    fun prusaLink() = cancelDuringUpload(PrinterProtocol.PRUSALINK)

    @Test
    fun flashForge() = cancelDuringUpload(PrinterProtocol.FLASHFORGE)

    private fun cancelDuringUpload(protocol: PrinterProtocol): Unit =
        runBlocking {
            val gcode = File.createTempFile("cancelled", ".gcode").apply { writeBytes(ByteArray(SIZE)) }
            try {
                SlowPrinter().use { printer ->
                    val target =
                        LanPrintManager.DiscoveredPrinter("127.0.0.1", "serial", "model", "name", protocol = protocol, port = printer.port)
                    val print =
                        launch(Dispatchers.IO) {
                            LanPrintManager().print(ContextWrapper(null), gcode, target) { ensureActive() }
                        }
                    assertTrue("no upload", printer.uploading.await(10, TimeUnit.SECONDS))
                    print.cancel()
                    printer.goOn.countDown()
                    val got = printer.received.get(10, TimeUnit.SECONDS)
                    assertTrue("the whole file got there", got < SIZE)
                }
            } finally {
                gcode.delete()
            }
        }

    /** Answers everything with {}, but stops in the middle of an upload until [goOn]. */
    private class SlowPrinter : AutoCloseable {
        private val socket =
            ServerSocket().apply {
                receiveBufferSize = 64 * 1024
                bind(InetSocketAddress("127.0.0.1", 0))
            }
        val port: Int get() = socket.localPort
        val uploading = CountDownLatch(1)
        val goOn = CountDownLatch(1)
        val received = CompletableFuture<Int>()

        init {
            thread(isDaemon = true) {
                try {
                    while (true) socket.accept().use { answer(it) }
                } catch (_: IOException) {
                }
            }
        }

        private fun answer(client: Socket) {
            val input = client.getInputStream().buffered()
            val head = generateSequence { input.line() }.takeWhile { it.isNotEmpty() }.toList()
            val length = head.firstOrNull { it.startsWith("Content-Length:", ignoreCase = true) }?.substringAfter(':')?.trim()?.toInt() ?: 0
            if (length < SIZE) {
                input.readUpTo(length)
            } else {
                val first = input.readUpTo(100_000)
                uploading.countDown()
                goOn.await()
                received.complete(first + input.readUpTo(length - first))
            }
            client.getOutputStream().write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".toByteArray())
        }

        private fun InputStream.line(): String = generateSequence { read().takeIf { it >= 0 && it != '\n'.code } }.map { it.toChar() }.joinToString("").trim()

        /** How many of [count] bytes there were before the connection ended. */
        private fun InputStream.readUpTo(count: Int): Int {
            val buffer = ByteArray(64 * 1024)
            var total = 0
            while (total < count) {
                val n =
                    try {
                        read(buffer, 0, minOf(buffer.size, count - total))
                    } catch (_: IOException) {
                        -1
                    }
                if (n < 0) break
                total += n
            }
            return total
        }

        override fun close() = socket.close()
    }

    private companion object {
        /** More than the connection holds by itself, which is 4 MB on Linux. */
        const val SIZE = 16_000_000
    }
}
