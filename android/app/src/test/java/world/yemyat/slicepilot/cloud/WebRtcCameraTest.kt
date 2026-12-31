package world.yemyat.slicepilot.cloud

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Base64

class WebRtcCameraTest {
    private val offer =
        listOf(
            "v=0",
            "m=video 9 UDP/TLS/RTP/SAVPF 96",
            "a=candidate:1 1 udp 2113937151 0f3c1e52-aaaa-4c1e-9a55-0123456789ab.local 51234 typ host generation 0",
            "a=candidate:2 1 udp 2113937151 192.168.1.20 51235 typ host",
            "a=candidate:3 1 udp 2113937151 169.254.3.4 51236 typ host",
            "a=candidate:4 1 udp 2113937151 fe80::1 51237 typ host",
            "a=end-of-candidates",
        )

    @Test
    fun addressesThePrinterCannotReachBecomeThePhonesOwn() {
        val lines = WebRtcCamera.rewriteOffer(offer.joinToString("\r\n", postfix = "\r\n"), "192.168.1.20").split("\r\n")
        assertEquals("a=candidate:1 1 udp 2113937151 192.168.1.20 51234 typ host generation 0", lines[2])
        assertEquals(offer[3], lines[3])
        assertEquals("a=candidate:3 1 udp 2113937151 192.168.1.20 51236 typ host", lines[4])
        assertEquals("a=candidate:4 1 udp 2113937151 192.168.1.20 51237 typ host", lines[5])
    }

    @Test
    fun everyLineEndsInCrLfAndNothingElseChanges() {
        val crlf = offer.joinToString("\r\n", postfix = "\r\n")
        assertEquals(crlf, WebRtcCamera.rewriteOffer(crlf, null))
        assertEquals(crlf, WebRtcCamera.rewriteOffer(offer.joinToString("\n"), null))
    }

    @Test
    fun h264FormatsNumberedBelow96AreLeftOut() {
        val offer =
            """
            v=0
            m=video 9 UDP/TLS/RTP/SAVPF 96 39 40 45 102 103
            a=rtpmap:96 H264/90000
            a=rtpmap:39 H264/90000
            a=rtcp-fb:39 nack pli
            a=fmtp:39 packetization-mode=0
            a=rtpmap:40 rtx/90000
            a=fmtp:40 apt=39
            a=rtpmap:45 AV1/90000
            a=rtpmap:102 H264/90000
            a=fmtp:103 apt=102
            """.trimIndent()
        val kept =
            """
            v=0
            m=video 9 UDP/TLS/RTP/SAVPF 96 45 102 103
            a=rtpmap:96 H264/90000
            a=rtpmap:45 AV1/90000
            a=rtpmap:102 H264/90000
            a=fmtp:103 apt=102
            """.trimIndent()
        assertEquals(kept.lines(), WebRtcCamera.rewriteOffer(offer, "192.168.1.20").trimEnd().lines())
    }

    @Test
    fun offerAndAnswerTravelAsBase64Json() {
        val sent = JSONObject(String(Base64.getDecoder().decode(WebRtcCamera.encodeOffer("v=0\r\n"))))
        assertEquals("offer", sent.getString("type"))
        assertEquals("v=0\r\n", sent.getString("sdp"))

        val answer = JSONObject().put("type", "answer").put("sdp", "v=0\r\ns=-\r\n").toString()
        assertEquals("v=0\r\ns=-\r\n", WebRtcCamera.decodeAnswer(Base64.getEncoder().encodeToString(answer.toByteArray())))
        assertEquals("v=0\r\ns=-\r\n", WebRtcCamera.decodeAnswer(answer))
        for (useless in listOf("", "busy", "{}", "<html></html>", Base64.getEncoder().encodeToString("{}".toByteArray()))) {
            assertNull(useless, WebRtcCamera.decodeAnswer(useless))
        }
    }

    @Test
    fun addressIsKeptOutOfTelemetry() {
        val url = WebRtcCamera.url("192.168.1.42")
        assertTrue(WebRtcCamera.isWebRtcUrl(url))
        assertEquals("http://192.168.1.42:8000/call/webrtc_local", WebRtcCamera.httpUrl(url))
        assertEquals("webrtc://<host>:8000/call/webrtc_local", CameraStream.sanitizeEndpoint(url))
    }
}
