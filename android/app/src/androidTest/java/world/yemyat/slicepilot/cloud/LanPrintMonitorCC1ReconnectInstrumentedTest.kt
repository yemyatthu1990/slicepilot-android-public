package world.yemyat.slicepilot.cloud

import android.util.Base64
import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.flow.first
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Test
import org.junit.runner.RunWith
import java.net.InetAddress
import java.net.ServerSocket
import java.security.MessageDigest
import kotlin.concurrent.thread

/**
 * A CC1 that is off when monitoring starts must be picked up once it comes online, without
 * the caller calling start() again (the monitor used to shut itself down after one failure).
 * A tiny SDCP WebSocket server on 127.0.0.1:3030 plays the printer.
 */
@RunWith(AndroidJUnit4::class)
class LanPrintMonitorCC1ReconnectInstrumentedTest {
    @Test
    fun reconnectsWhenPrinterComesOnline() = runBlocking {
        val monitor = LanPrintMonitorCC1()
        try {
            // Printer "off": nothing listens on 3030.
            assertFalse(monitor.start("127.0.0.1", "MB-TEST", ""))

            val server = ServerSocket(LanPrintMonitorCC1.CC1_WS_PORT, 1, InetAddress.getByName("127.0.0.1"))
            thread(isDaemon = true) { server.use { servePrinter(it) } }

            val status = withTimeoutOrNull(20_000) { monitor.status.first { it != null } }
            assertNotNull("monitor did not reconnect after the printer came online", status)
            assertEquals(215f, status!!.nozzleTemp)
        } finally {
            monitor.shutdown()
        }
    }

    private fun servePrinter(server: ServerSocket) {
        val socket = server.accept()
        val input = socket.getInputStream().bufferedReader(Charsets.ISO_8859_1)
        var key = ""
        while (true) {
            val line = input.readLine() ?: return
            if (line.isEmpty()) break
            if (line.startsWith("Sec-WebSocket-Key:", ignoreCase = true)) key = line.substringAfter(':').trim()
        }
        val accept =
            Base64.encodeToString(
                MessageDigest.getInstance("SHA-1").digest((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray()),
                Base64.NO_WRAP,
            )
        val out = socket.getOutputStream()
        out.write(
            ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
                "Sec-WebSocket-Accept: $accept\r\n\r\n").toByteArray(),
        )
        val payload =
            """{"Topic":"sdcp/status/MB-TEST","Data":{"Status":{"TempOfNozzle":215,"TempTargetNozzle":220}}}"""
                .toByteArray()
        out.write(byteArrayOf(0x81.toByte(), payload.size.toByte()) + payload) // unmasked text frame (< 126 bytes)
        out.flush()
        Thread.sleep(5_000) // keep the socket open while the test reads the status
        socket.close()
    }
}
