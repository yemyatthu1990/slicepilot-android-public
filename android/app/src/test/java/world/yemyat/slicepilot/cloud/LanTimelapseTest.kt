package world.yemyat.slicepilot.cloud

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.net.ServerSocket
import kotlin.concurrent.thread

class LanTimelapseTest {

    @Test
    fun capabilities_cloudPrintersAreDisabled() {
        val cap = LanTimelapse.capabilitiesFor(
            protocol = PrinterProtocol.CC2_MQTT,
            isLocal = false,
            model = "Centauri Carbon 2",
        )
        assertFalse(cap.canRecord)
        assertFalse(cap.canList)
        assertFalse(cap.canDownload)
        assertFalse(cap.canDelete)
        assertFalse(cap.cloudModeOnly)
        assertFalse(cap.canShowEntry)

        val cloudCap = LanTimelapse.capabilitiesFor(
            protocol = null,
            isLocal = false,
            model = "Centauri Carbon 2",
            isCloudPrinter = true,
        )
        assertFalse(cloudCap.canRecord)
        assertFalse(cloudCap.canList)
        assertTrue(cloudCap.cloudModeOnly)
        assertTrue(cloudCap.canShowEntry)
    }

    @Test
    fun capabilities_matrixMatchesProtocolSupport() {
        val cc2 = LanTimelapse.capabilitiesFor(PrinterProtocol.CC2_MQTT, isLocal = true)
        assertTrue(cc2.canRecord && cc2.canList && cc2.canDownload && !cc2.canDelete)

        val cc1 = LanTimelapse.capabilitiesFor(PrinterProtocol.CC1_SDCP, isLocal = true)
        assertTrue(cc1.canRecord && cc1.canList && cc1.canDownload && !cc1.canDelete)

        val bambu = LanTimelapse.capabilitiesFor(PrinterProtocol.BAMBU_LAN, isLocal = true)
        assertTrue(bambu.canRecord && bambu.canList && bambu.canDownload && bambu.canDelete)

        val ff = LanTimelapse.capabilitiesFor(PrinterProtocol.FLASHFORGE, isLocal = true)
        assertTrue(ff.canRecord && !ff.canList && !ff.canDownload && !ff.canDelete)

        val anyDefault = LanTimelapse.capabilitiesFor(PrinterProtocol.ANYCUBIC_LAN, isLocal = true, anycubicTimelapseSupported = null)
        assertTrue(anyDefault.canRecord && anyDefault.canList && !anyDefault.canDownload && anyDefault.canDelete)

        val anyNoCam = LanTimelapse.capabilitiesFor(PrinterProtocol.ANYCUBIC_LAN, isLocal = true, anycubicTimelapseSupported = false)
        assertFalse(anyNoCam.canRecord)
        assertTrue(anyNoCam.canList && !anyNoCam.canDownload && anyNoCam.canDelete)

        val mrNoPlugin = LanTimelapse.capabilitiesFor(PrinterProtocol.MOONRAKER, isLocal = true, model = "Voron", moonrakerTimelapseSupported = false)
        assertFalse(mrNoPlugin.canRecord || mrNoPlugin.canList)

        val mrPlugin = LanTimelapse.capabilitiesFor(PrinterProtocol.MOONRAKER, isLocal = true, model = "Voron", moonrakerTimelapseSupported = true)
        assertTrue(mrPlugin.canRecord && mrPlugin.canList && mrPlugin.canDownload && mrPlugin.canDelete)

        val u1 = LanTimelapse.capabilitiesFor(PrinterProtocol.MOONRAKER, isLocal = true, model = "Snapmaker U1", moonrakerTimelapseSupported = false)
        assertTrue(u1.canRecord && u1.canList && u1.canDownload && u1.canDelete)

        val creality = LanTimelapse.capabilitiesFor(PrinterProtocol.CREALITY_WS, isLocal = true)
        assertTrue(creality.canRecord && creality.canList && creality.canDownload && creality.canDelete)

        val octo = LanTimelapse.capabilitiesFor(PrinterProtocol.OCTOPRINT, isLocal = true)
        assertTrue(octo.canRecord && octo.canList && octo.canDownload && octo.canDelete)

        val prusa = LanTimelapse.capabilitiesFor(PrinterProtocol.PRUSALINK, isLocal = true)
        assertFalse(prusa.canRecord || prusa.canList)
    }

    @Test
    fun startPrintPayloads_includeTimelapseFlag() {
        val cc2On = CloudPrintManager.buildCc2StartPrintConfig(emptyList(), bedLeveling = true, timelapse = true)
        assertEquals(true, cc2On.getBoolean("delay_video"))
        assertEquals(true, cc2On.getBoolean("bedlevel_force"))

        val cc2Off = CloudPrintManager.buildCc2StartPrintConfig(emptyList(), bedLeveling = false)
        assertEquals(false, cc2Off.getBoolean("delay_video"))

        val cc1On = LanPrintManager.buildCc1StartPrintParams("benchy.gcode", emptyList(), bedLeveling = false, timelapse = true)
        assertEquals(1, cc1On.getInt("Tlp_Switch"))
        assertEquals(0, cc1On.getInt("Calibration_switch"))

        val u1Lines = LanPrintManager.buildSnapmakerU1PrePrintGcode(emptyList(), bedLeveling = true, timelapse = true)
        assertEquals(listOf("SET_PRINT_PREFERENCES BED_LEVEL=1 TIME_LAPSE=1"), u1Lines)
    }

    @Test
    fun parseCc2HistoryTimelapses_handlesStatusesAndOrdering() {
        val reply = JSONObject().put(
            "result",
            JSONObject().put(
                "history_task_list",
                JSONArray()
                    .put(
                        JSONObject()
                            .put("task_id", "t0")
                            .put("task_name", "none.gcode")
                            .put("begin_time", 100L)
                            .put("time_lapse_video_status", 0)
                            .put("time_lapse_video_url", ""),
                    )
                    .put(
                        JSONObject()
                            .put("task_id", "t1")
                            .put("task_name", "benchy.gcode")
                            .put("begin_time", 200L)
                            .put("time_lapse_video_status", 1)
                            .put("time_lapse_video_url", "picture/benchy20261230"),
                    )
                    .put(
                        JSONObject()
                            .put("task_id", "t2")
                            .put("task_name", "vase.gcode")
                            .put("begin_time", 300L)
                            .put("end_time", 4779L)
                            .put("time_lapse_video_status", 2)
                            .put("time_lapse_video_url", "video/vase20261230.mp4")
                            .put("time_lapse_video_size", 4_200_000L)
                            .put("time_lapse_video_duration", 24)
                            .put("thumbnail_url", "http://192.168.1.50/thumb/vase.png"),
                    )
                    .put(
                        JSONObject()
                            .put("task_id", "t3")
                            .put("task_name", "gone.gcode")
                            .put("begin_time", 400L)
                            .put("time_lapse_video_status", 3)
                            .put("time_lapse_video_url", ""),
                    ),
            ),
        )
        val parsed = LanTimelapse.parseCc2HistoryTimelapses(reply)
        assertEquals(2, parsed.size)
        assertEquals("t2", parsed[0].id)
        assertEquals(TimelapseVideoState.READY, parsed[0].state)
        assertEquals("video/vase20261230.mp4", parsed[0].remotePath)
        assertEquals(4_200_000L, parsed[0].sizeBytes)
        assertEquals(24, parsed[0].durationSec)
        assertEquals(4479, parsed[0].printDurationSec)
        assertEquals("http://192.168.1.50/thumb/vase.png", parsed[0].thumbnailUrl)
        assertFalse(parsed[0].canDelete)

        assertEquals("t1", parsed[1].id)
        assertEquals(TimelapseVideoState.NEEDS_RENDER, parsed[1].state)
        assertEquals("picture/benchy20261230", parsed[1].remotePath)
    }

    @Test
    fun parseCc1HistoryTimelapses_mapsReadyAndGenerating() {
        val detail = JSONObject().put(
            "HistoryDetailList",
            JSONArray()
                .put(
                    JSONObject()
                        .put("TaskId", "a")
                        .put("TaskName", "cube.gcode")
                        .put("BeginTime", 1700000000L)
                        .put("TimeLapseVideoStatus", 1)
                        .put("TimeLapseVideoUrl", "/local/cube.mp4"),
                )
                .put(
                    JSONObject()
                        .put("TaskId", "b")
                        .put("TaskName", "boat.gcode")
                        .put("BeginTime", 1700000500L)
                        .put("TimeLapseVideoStatus", 3)
                        .put("TimeLapseVideoUrl", ""),
                )
                .put(
                    JSONObject()
                        .put("TaskId", "c")
                        .put("TaskName", "deleted.gcode")
                        .put("TimeLapseVideoStatus", 2)
                        .put("TimeLapseVideoUrl", "/local/del.mp4"),
                ),
        )
        val parsed = LanTimelapse.parseCc1HistoryTimelapses(detail)
        assertEquals(2, parsed.size)
        assertEquals(TimelapseVideoState.READY, parsed[0].state)
        assertEquals("http://192.168.1.50/local/cube.mp4", LanTimelapse.resolveCc1Url("192.168.1.50", parsed[0].remotePath))
        assertEquals(TimelapseVideoState.RENDERING, parsed[1].state)
    }

    @Test
    fun parseBambuFtpsList_filtersVideosAndSkipsDirsAndThumbnails() {
        val listing = """
            total 12
            drwxr-xr-x 2 root root 4096 Dec 30 10:00 thumbnail
            -rw-r--r-- 1 root root 15432100 Dec 30 10:01 video_2026-12-30_10-01-00.avi
            -rw-r--r-- 1 root root 84210 Dec 30 10:01 video_2026-12-30_10-01-00.jpg
            -rw-r--r-- 1 root root 9876543 Dec 29 09:00 plate_1.mp4
        """.trimIndent()
        val parsed = LanTimelapse.parseBambuFtpsList(listing)
        assertEquals(2, parsed.size)
        assertEquals("/timelapse/video_2026-12-30_10-01-00.avi", parsed[0].remotePath)
        assertEquals(15432100L, parsed[0].sizeBytes)
        assertTrue(parsed[0].canDelete)
        assertEquals("/timelapse/plate_1.mp4", parsed[1].remotePath)
    }

    @Test
    fun parseMoonrakerOctoCrealityAnycubic_extractMetadata() {
        val mr = JSONObject().put(
            "result",
            JSONArray()
                .put(JSONObject().put("path", "timelapse_cube.mp4").put("size", 2048000L).put("modified", 1700000100.5).put("print_duration", 3660.0))
                .put(JSONObject().put("path", "timelapse_cube.jpg").put("size", 12000L).put("modified", 1700000100.5)),
        )
        val mrList = LanTimelapse.parseMoonrakerTimelapses(mr, "timelapse", baseUrl = "http://192.168.1.88:7125")
        assertEquals(1, mrList.size)
        assertEquals("timelapse/timelapse_cube.mp4", mrList[0].remotePath)
        assertEquals(3660, mrList[0].printDurationSec)
        assertEquals("http://192.168.1.88:7125/server/files/timelapse/timelapse_cube.jpg", mrList[0].thumbnailUrl)

        val octo = JSONObject().put(
            "files",
            JSONArray().put(
                JSONObject()
                    .put("name", "benchy_2026.mp4")
                    .put("bytes", 1800192L)
                    .put("url", "/downloads/timelapse/benchy_2026.mp4"),
            ),
        )
        val octoList = LanTimelapse.parseOctoPrintTimelapses(octo)
        assertEquals(1, octoList.size)
        assertEquals("/downloads/timelapse/benchy_2026.mp4", octoList[0].remotePath)

        val creality = JSONArray()
            .put(JSONObject().put("filename", "1764698892.mp4").put("size", 3500000L))
        val crList = LanTimelapse.parseCrealityVideoList(creality)
        assertEquals(1, crList.size)
        assertEquals(1764698892L, crList[0].timestampSec)

        val anycubic = JSONObject().put(
            "data",
            JSONObject().put(
                "records",
                JSONArray().put(
                    JSONObject()
                        .put("filename", "cube-20261230.mp4")
                        .put("main_file_name", "cube.gcode")
                        .put("createTime", 1767000000L)
                        .put("duration", 19)
                        .put("fileSize", 5432100L)
                        .put("fileKey", "k1"),
                ),
            ),
        )
        val anyList = LanTimelapse.parseAnycubicVideoList(anycubic)
        assertEquals(1, anyList.size)
        assertEquals(TimelapseVideoState.PRINTER_ONLY, anyList[0].state)
        assertEquals(19, anyList[0].durationSec)
        assertTrue(anyList[0].canDelete)
    }

    @Test
    fun cc2HttpDownload_handlesDualContentLengthAndChunkedHeaders() {
        val payload = "FTYPMP4-FAKE-TIMELAPSE-VIDEO-BYTES-0123456789".toByteArray(Charsets.US_ASCII)
        val server = ServerSocket(0)
        val port = server.localPort
        var receivedRequestLine = ""
        val worker = thread {
            server.accept().use { sock ->
                val br = sock.getInputStream().bufferedReader(Charsets.US_ASCII)
                receivedRequestLine = br.readLine().orEmpty()
                while (true) {
                    val line = br.readLine() ?: break
                    if (line.isEmpty()) break
                }
                val chunk1 = payload.copyOfRange(0, 16)
                val chunk2 = payload.copyOfRange(16, payload.size)
                val out = sock.getOutputStream()
                val headers =
                    "HTTP/1.1 200 OK\r\n" +
                        "Content-Length: ${payload.size}\r\n" +
                        "Transfer-Encoding: chunked\r\n" +
                        "Content-Disposition: attachment; filename=\"video/my print (1)+a.mp4\"\r\n\r\n"
                out.write(headers.toByteArray(Charsets.US_ASCII))
                out.write("${chunk1.size.toString(16)}\r\n".toByteArray(Charsets.US_ASCII))
                out.write(chunk1)
                out.write("\r\n".toByteArray(Charsets.US_ASCII))
                out.write("${chunk2.size.toString(16)}\r\n".toByteArray(Charsets.US_ASCII))
                out.write(chunk2)
                out.write("\r\n0\r\n\r\n".toByteArray(Charsets.US_ASCII))
                out.flush()
            }
            server.close()
        }

        val dest = File.createTempFile("cc2_tl_", ".mp4")
        try {
            val res = LanTimelapse.cc2HttpDownload(
                host = "127.0.0.1",
                port = port,
                token = "123456",
                remotePath = "video/my print (1)+a.mp4",
                destFile = dest,
                headerTimeoutMs = 3_000,
            )
            worker.join(3_000)
            assertTrue("Expected Ok, got $res", res is CloudResult.Ok)
            assertEquals(String(payload, Charsets.US_ASCII), dest.readText(Charsets.US_ASCII))
            assertTrue(
                "Expected full RFC 3986 encoding in $receivedRequestLine",
                receivedRequestLine.contains("file_name=video%2Fmy%20print%20%281%29%2Ba.mp4"),
            )
        } finally {
            dest.delete()
        }
    }

    @Test
    fun cc2HttpDownload_silentMissingFileTimesOutFast() {
        val server = ServerSocket(0)
        val port = server.localPort
        val worker = thread {
            try {
                server.accept().use { sock ->
                    val br = sock.getInputStream().bufferedReader(Charsets.US_ASCII)
                    while (true) {
                        val line = br.readLine() ?: break
                        if (line.isEmpty()) break
                    }
                    // Simulate CC2 silence on missing file / mid-print
                    Thread.sleep(1_500)
                }
            } catch (_: Exception) {
            } finally {
                try { server.close() } catch (_: Exception) {}
            }
        }
        val dest = File.createTempFile("cc2_silent_", ".mp4")
        try {
            val res = LanTimelapse.cc2HttpDownload(
                host = "127.0.0.1",
                port = port,
                token = "123456",
                remotePath = "video/deleted.mp4",
                destFile = dest,
                headerTimeoutMs = 400,
            )
            assertTrue("Expected Err on silent timeout, got $res", res is CloudResult.Err)
        } finally {
            dest.delete()
            worker.join(2_000)
        }
    }
}
