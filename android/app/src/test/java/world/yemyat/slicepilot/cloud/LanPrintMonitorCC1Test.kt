package world.yemyat.slicepilot.cloud

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.EOFException
import java.io.IOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.ProtocolException
import java.net.SocketException
import java.net.SocketTimeoutException

class LanPrintMonitorCC1Test {
    @Test
    fun printerOffOrAsleepCountsAsUnreachable() {
        assertTrue(LanPrintMonitorCC1.isUnreachable(null)) // connect timed out with no callback
        assertTrue(LanPrintMonitorCC1.isUnreachable(ConnectException("failed to connect to /192.168.1.20 (port 3030)")))
        assertTrue(LanPrintMonitorCC1.isUnreachable(NoRouteToHostException("No route to host")))
        assertTrue(LanPrintMonitorCC1.isUnreachable(SocketTimeoutException("connect timed out")))
        assertTrue(LanPrintMonitorCC1.isUnreachable(SocketException("Network is unreachable")))
    }

    @Test
    fun protocolProblemsStillReportAsErrors() {
        assertFalse(LanPrintMonitorCC1.isUnreachable(ProtocolException("Expected HTTP 101 response but was '404 Not Found'")))
        assertFalse(LanPrintMonitorCC1.isUnreachable(EOFException()))
        assertFalse(LanPrintMonitorCC1.isUnreachable(IOException("unexpected end of stream")))
        assertFalse(LanPrintMonitorCC1.isUnreachable(SocketException("Connection reset")))
    }
}
