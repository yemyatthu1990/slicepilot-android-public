package world.yemyat.slicepilot.cloud

import android.util.Log
import com.hivemq.client.mqtt.MqttClient
import com.hivemq.client.mqtt.mqtt3.Mqtt3AsyncClient
import com.hivemq.client.mqtt.mqtt3.message.auth.Mqtt3SimpleAuth
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONObject
import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.TimeUnit
import kotlin.coroutines.coroutineContext

enum class TimelapseVideoState {
    /** Downloadable video file exists on the printer. */
    READY,
    /** Elegoo CC2 status 1: raw frames (`picture/...`) exist and need method `1051` rendering. */
    NEEDS_RENDER,
    /** Printer is currently composing/rendering the video. */
    RENDERING,
    /** Stored on the printer with no known LAN download route (Anycubic LAN). */
    PRINTER_ONLY,
}

data class TimelapseVideo(
    val id: String,
    val title: String,
    val filename: String,
    val remotePath: String,
    val sizeBytes: Long? = null,
    val durationSec: Int? = null,
    /** Print duration reported by the printer in seconds, if available. */
    val printDurationSec: Int? = null,
    /** Opaque ordering key / epoch seconds (printer clocks may drift; sort newest-first). */
    val timestampSec: Long? = null,
    /** Optional HTTP thumbnail URL on the printer (e.g. Moonraker .jpg sidecar or CC2/CC1 preview). */
    val thumbnailUrl: String? = null,
    val state: TimelapseVideoState = TimelapseVideoState.READY,
    val canDelete: Boolean = false,
)

data class TimelapseCapabilities(
    val canRecord: Boolean = false,
    val canList: Boolean = false,
    val canDownload: Boolean = false,
    val canDelete: Boolean = false,
    /** True on non-demo cloud printers where time-lapses require switching to Wi-Fi (LAN) mode. */
    val cloudModeOnly: Boolean = false,
) {
    val canShowEntry: Boolean get() = canList || cloudModeOnly

    companion object {
        val NONE = TimelapseCapabilities()
        val CLOUD_ONLY = TimelapseCapabilities(cloudModeOnly = true)
    }
}

/**
 * Wi-Fi / LAN time-lapse video listing, CC2 rendering (`1051`), downloading, and deletion
 * across all supported local printer protocols.
 */
object LanTimelapse {
    private const val TAG = "LanTimelapse"
    private const val METHOD_PRINT_TASK_LIST = 1036
    private const val METHOD_TIMELAPSE_RENDER = 1051
    private val VIDEO_EXTENSIONS = setOf("mp4", "avi", "mkv", "mov", "webm", "mpg", "mpeg")

    private val httpClient by lazy {
        SharedHttpClient.base.newBuilder()
            .connectTimeout(8, TimeUnit.SECONDS)
            .readTimeout(60, TimeUnit.SECONDS)
            .build()
    }

    /**
     * Determine Wi-Fi time-lapse capabilities for the selected printer.
     * Cloud printers always return [TimelapseCapabilities.NONE].
     */
    fun capabilitiesFor(
        protocol: PrinterProtocol?,
        isLocal: Boolean,
        model: String = "",
        moonrakerTimelapseSupported: Boolean = false,
        anycubicTimelapseSupported: Boolean? = null,
        isCloudPrinter: Boolean = false,
    ): TimelapseCapabilities {
        if (!isLocal || protocol == null) {
            return if (isCloudPrinter) TimelapseCapabilities.CLOUD_ONLY else TimelapseCapabilities.NONE
        }
        val isU1 = model.contains("Snapmaker U1", ignoreCase = true)
        return when (protocol) {
            PrinterProtocol.CC2_MQTT ->
                TimelapseCapabilities(canRecord = true, canList = true, canDownload = true, canDelete = false)
            PrinterProtocol.CC1_SDCP ->
                TimelapseCapabilities(canRecord = true, canList = true, canDownload = true, canDelete = false)
            PrinterProtocol.BAMBU_LAN ->
                TimelapseCapabilities(canRecord = true, canList = true, canDownload = true, canDelete = true)
            PrinterProtocol.FLASHFORGE ->
                TimelapseCapabilities(canRecord = true, canList = false, canDownload = false, canDelete = false)
            PrinterProtocol.ANYCUBIC_LAN ->
                TimelapseCapabilities(
                    canRecord = anycubicTimelapseSupported != false,
                    canList = true,
                    canDownload = false,
                    canDelete = true,
                )
            PrinterProtocol.CREALITY_WS ->
                TimelapseCapabilities(canRecord = true, canList = true, canDownload = true, canDelete = true)
            PrinterProtocol.OCTOPRINT ->
                TimelapseCapabilities(canRecord = true, canList = true, canDownload = true, canDelete = true)
            PrinterProtocol.MOONRAKER -> {
                val supported = isU1 || moonrakerTimelapseSupported
                TimelapseCapabilities(
                    canRecord = supported,
                    canList = supported,
                    canDownload = supported,
                    canDelete = supported,
                )
            }
            PrinterProtocol.PRUSALINK -> TimelapseCapabilities.NONE
        }
    }

    /** RFC 3986 percent-encoding for every UTF-8 byte outside `A-Za-z0-9._~-`. */
    internal fun percentEncodeRfc3986(value: String): String {
        val bytes = value.toByteArray(Charsets.UTF_8)
        val sb = StringBuilder(bytes.size * 2)
        for (b in bytes) {
            val c = b.toInt() and 0xFF
            val unreserved =
                (c in 'A'.code..'Z'.code) ||
                    (c in 'a'.code..'z'.code) ||
                    (c in '0'.code..'9'.code) ||
                    c == '-'.code || c == '.'.code || c == '_'.code || c == '~'.code
            if (unreserved) {
                sb.append(c.toChar())
            } else {
                sb.append('%')
                sb.append("0123456789ABCDEF"[c ushr 4])
                sb.append("0123456789ABCDEF"[c and 0x0F])
            }
        }
        return sb.toString()
    }

    /** Encode each `/` path segment with RFC 3986 while keeping `/` separators intact. */
    internal fun encodePathSegments(path: String): String =
        path.trimStart('/').split('/').joinToString("/") { percentEncodeRfc3986(it) }

    internal fun isVideoFilename(name: String): Boolean {
        val ext = name.substringAfterLast('.', "").lowercase()
        return ext in VIDEO_EXTENSIONS
    }

    internal fun sanitizeLocalFilename(raw: String, fallbackExt: String = "mp4"): String {
        val base = raw.substringAfterLast('/').substringAfterLast('\\').trim()
        val cleaned = base.replace(Regex("""[^\w.\-()]"""), "_").ifBlank { "timelapse" }
        return if (isVideoFilename(cleaned)) cleaned else "$cleaned.$fallbackExt"
    }

    // ---------------- List ----------------

    suspend fun listVideos(
        printer: LanPrintManager.DiscoveredPrinter,
        accessCode: String,
        cc2Monitor: LanPrintMonitor? = null,
        isSnapmakerU1: Boolean = false,
    ): CloudResult<List<TimelapseVideo>> =
        withContext(Dispatchers.IO) {
            when (printer.protocol) {
                PrinterProtocol.CC2_MQTT -> listCc2(printer, accessCode, cc2Monitor)
                PrinterProtocol.CC1_SDCP -> listCc1(printer)
                PrinterProtocol.BAMBU_LAN -> listBambu(printer, accessCode)
                PrinterProtocol.MOONRAKER -> listMoonraker(printer, accessCode, isSnapmakerU1)
                PrinterProtocol.CREALITY_WS -> listCreality(printer)
                PrinterProtocol.OCTOPRINT -> listOctoPrint(printer, accessCode)
                PrinterProtocol.ANYCUBIC_LAN -> listAnycubic(printer)
                PrinterProtocol.FLASHFORGE, PrinterProtocol.PRUSALINK -> CloudResult.Ok(emptyList())
            }
        }

    // ---------------- Render (CC2 1051) ----------------

    /**
     * Trigger Elegoo CC2 method `1051` (`{"url": "picture/<name><ts>"}`) to compose raw frames into
     * a downloadable MP4, then poll `1036` until the entry reaches status `2` (ready) or `3` (missing).
     */
    suspend fun renderCc2Video(
        printer: LanPrintManager.DiscoveredPrinter,
        accessCode: String,
        video: TimelapseVideo,
        cc2Monitor: LanPrintMonitor? = null,
    ): CloudResult<TimelapseVideo> =
        withContext(Dispatchers.IO) {
            if (printer.protocol != PrinterProtocol.CC2_MQTT) {
                return@withContext CloudResult.Err(AppStrings.get(R.string.tl_err_render_unsupported))
            }
            if (!video.remotePath.startsWith("picture/")) {
                return@withContext CloudResult.Err(AppStrings.get(R.string.tl_err_render_invalid_path))
            }
            val token = accessCode.ifBlank { LanPrintManager.CC2_DEFAULT_TOKEN }
            val ack =
                cc2Rpc(
                    printer = printer,
                    token = token,
                    method = METHOD_TIMELAPSE_RENDER,
                    params = JSONObject().put("url", video.remotePath),
                    cc2Monitor = cc2Monitor,
                    timeoutMs = 12_000L,
                ) ?: return@withContext CloudResult.Err(AppStrings.get(R.string.lan_err_no_response))
            val errCode = ack.optJSONObject("result")?.optInt("error_code", 0) ?: 0
            if (errCode != 0) {
                return@withContext CloudResult.Err(AppStrings.get(R.string.tl_err_render_failed))
            }

            val deadline = System.currentTimeMillis() + 90_000L
            while (System.currentTimeMillis() < deadline) {
                coroutineContext.ensureActive()
                delay(2_500L)
                val listReply =
                    cc2Rpc(
                        printer = printer,
                        token = token,
                        method = METHOD_PRINT_TASK_LIST,
                        params = JSONObject(),
                        cc2Monitor = cc2Monitor,
                        timeoutMs = 10_000L,
                    ) ?: continue
                val entries = listReply.optJSONObject("result")?.optJSONArray("history_task_list") ?: continue
                for (i in 0 until entries.length()) {
                    val obj = entries.optJSONObject(i) ?: continue
                    if (obj.optString("task_id") == video.id) {
                        val st = obj.optInt("time_lapse_video_status", 0)
                        if (st == 2) {
                            val parsed = parseCc2HistoryTimelapses(listReply, printer.ip, token).firstOrNull { it.id == video.id }
                            if (parsed != null) return@withContext CloudResult.Ok(parsed)
                        } else if (st == 3 || st == 0) {
                            return@withContext CloudResult.Err(AppStrings.get(R.string.tl_err_no_raw_frames))
                        }
                        break
                    }
                }
            }
            CloudResult.Err(AppStrings.get(R.string.tl_err_render_timeout))
        }

    // ---------------- Download ----------------

    suspend fun downloadVideo(
        printer: LanPrintManager.DiscoveredPrinter,
        accessCode: String,
        video: TimelapseVideo,
        destFile: File,
        onProgress: (downloadedBytes: Long, totalBytes: Long?) -> Unit = { _, _ -> },
    ): CloudResult<File> =
        withContext(Dispatchers.IO) {
            when (printer.protocol) {
                PrinterProtocol.CC2_MQTT -> {
                    val token = accessCode.ifBlank { LanPrintManager.CC2_DEFAULT_TOKEN }
                    val res =
                        cc2HttpDownload(
                            host = printer.ip,
                            port = 80,
                            token = token,
                            remotePath = video.remotePath,
                            destFile = destFile,
                            expectedBytes = video.sizeBytes,
                            onProgress = onProgress,
                        )
                    when (res) {
                        is CloudResult.Ok -> CloudResult.Ok(destFile)
                        is CloudResult.Err -> res
                    }
                }
                PrinterProtocol.CC1_SDCP -> {
                    val url = resolveCc1Url(printer.ip, video.remotePath)
                    httpDownload(
                        url = url,
                        headers = emptyMap(),
                        destFile = destFile,
                        expectedBytes = video.sizeBytes,
                        busyOn500 = true,
                        onProgress = onProgress,
                    )
                }
                PrinterProtocol.BAMBU_LAN -> {
                    when (
                        val r =
                            LanPrintMonitorBambu.downloadTimelapseFtps(
                                host = printer.ip,
                                accessCode = accessCode,
                                remotePath = video.remotePath,
                                destFile = destFile,
                                expectedBytes = video.sizeBytes,
                                onProgress = onProgress,
                            )
                    ) {
                        is CloudResult.Ok -> CloudResult.Ok(destFile)
                        is CloudResult.Err -> r
                    }
                }
                PrinterProtocol.MOONRAKER -> {
                    val port = if (printer.port in 1..65535) printer.port else PrinterProtocol.MOONRAKER.defaultPort
                    val base = if (port == 80) "http://${printer.ip}" else "http://${printer.ip}:$port"
                    val key = LanPrintMonitorMoonraker.sendableKey(accessCode)
                    val headers =
                        if (key.isNotBlank() && key != LanPrintManager.CC2_DEFAULT_TOKEN) {
                            mapOf("X-Api-Key" to key)
                        } else {
                            emptyMap()
                        }
                    val url = "$base/server/files/${encodePathSegments(video.remotePath)}"
                    httpDownload(url, headers, destFile, video.sizeBytes, busyOn500 = false, onProgress = onProgress)
                }
                PrinterProtocol.CREALITY_WS -> {
                    val path =
                        if (video.remotePath.startsWith("http://") || video.remotePath.startsWith("https://")) {
                            video.remotePath
                        } else if (video.remotePath.startsWith("/")) {
                            "http://${printer.ip}${video.remotePath}"
                        } else {
                            "http://${printer.ip}/downloads/video/${encodePathSegments(video.remotePath)}"
                        }
                    httpDownload(path, emptyMap(), destFile, video.sizeBytes, busyOn500 = false, onProgress = onProgress)
                }
                PrinterProtocol.OCTOPRINT -> {
                    val port = if (printer.port in 1..65535) printer.port else PrinterProtocol.OCTOPRINT.defaultPort
                    val base = if (port == 80) "http://${printer.ip}" else "http://${printer.ip}:$port"
                    val key = LanPrintMonitorMoonraker.sendableKey(accessCode)
                    val headers = if (key.isNotBlank()) mapOf("X-Api-Key" to key) else emptyMap()
                    val url =
                        if (video.remotePath.startsWith("http://") || video.remotePath.startsWith("https://")) {
                            video.remotePath
                        } else {
                            val rel = if (video.remotePath.startsWith("/")) video.remotePath else "/downloads/timelapse/${encodePathSegments(video.remotePath)}"
                            "$base$rel"
                        }
                    httpDownload(url, headers, destFile, video.sizeBytes, busyOn500 = false, onProgress = onProgress)
                }
                PrinterProtocol.ANYCUBIC_LAN ->
                    CloudResult.Err(AppStrings.get(R.string.tl_anycubic_no_lan_download))
                PrinterProtocol.FLASHFORGE, PrinterProtocol.PRUSALINK ->
                    CloudResult.Err(AppStrings.get(R.string.tl_err_download_unsupported))
            }
        }

    // ---------------- Delete ----------------

    suspend fun deleteVideo(
        printer: LanPrintManager.DiscoveredPrinter,
        accessCode: String,
        video: TimelapseVideo,
    ): CloudResult<Unit> =
        withContext(Dispatchers.IO) {
            when (printer.protocol) {
                PrinterProtocol.BAMBU_LAN ->
                    LanPrintMonitorBambu.deleteTimelapseFtps(printer.ip, accessCode, video.remotePath)
                PrinterProtocol.MOONRAKER -> {
                    val port = if (printer.port in 1..65535) printer.port else PrinterProtocol.MOONRAKER.defaultPort
                    val base = if (port == 80) "http://${printer.ip}" else "http://${printer.ip}:$port"
                    val key = LanPrintMonitorMoonraker.sendableKey(accessCode)
                    val req = Request.Builder()
                        .url("$base/server/files/${encodePathSegments(video.remotePath)}")
                        .delete()
                        .apply {
                            if (key.isNotBlank() && key != LanPrintManager.CC2_DEFAULT_TOKEN) {
                                header("X-Api-Key", key)
                            }
                        }
                        .build()
                    try {
                        httpClient.newCall(req).execute().use { r ->
                            if (r.isSuccessful) CloudResult.Ok(Unit)
                            else CloudResult.Err("HTTP ${r.code}")
                        }
                    } catch (e: Exception) {
                        CloudResult.Err(LanPrintManager.friendlyLanError(printer.ip, e.message ?: e.javaClass.simpleName))
                    }
                }
                PrinterProtocol.OCTOPRINT -> {
                    val port = if (printer.port in 1..65535) printer.port else PrinterProtocol.OCTOPRINT.defaultPort
                    val base = if (port == 80) "http://${printer.ip}" else "http://${printer.ip}:$port"
                    val key = LanPrintMonitorMoonraker.sendableKey(accessCode)
                    val name = video.filename
                    val req = Request.Builder()
                        .url("$base/api/timelapse/${percentEncodeRfc3986(name)}")
                        .delete()
                        .apply { if (key.isNotBlank()) header("X-Api-Key", key) }
                        .build()
                    try {
                        httpClient.newCall(req).execute().use { r ->
                            if (r.isSuccessful) CloudResult.Ok(Unit)
                            else CloudResult.Err("HTTP ${r.code}")
                        }
                    } catch (e: Exception) {
                        CloudResult.Err(LanPrintManager.friendlyLanError(printer.ip, e.message ?: e.javaClass.simpleName))
                    }
                }
                PrinterProtocol.CREALITY_WS ->
                    LanPrintMonitorCreality.deleteVideo(printer, video.filename)
                PrinterProtocol.ANYCUBIC_LAN ->
                    LanPrintMonitorAnycubic.deleteVideo(printer, video.remotePath)
                else -> CloudResult.Err(AppStrings.get(R.string.tl_err_delete_unsupported))
            }
        }

    // ---------------- Protocol-specific listing ----------------

    private suspend fun listCc2(
        printer: LanPrintManager.DiscoveredPrinter,
        accessCode: String,
        cc2Monitor: LanPrintMonitor?,
    ): CloudResult<List<TimelapseVideo>> {
        val token = accessCode.ifBlank { LanPrintManager.CC2_DEFAULT_TOKEN }
        val reply =
            cc2Rpc(
                printer = printer,
                token = token,
                method = METHOD_PRINT_TASK_LIST,
                params = JSONObject(),
                cc2Monitor = cc2Monitor,
                timeoutMs = 10_000L,
            ) ?: return CloudResult.Err(AppStrings.get(R.string.lan_err_no_response))
        return CloudResult.Ok(parseCc2HistoryTimelapses(reply, printer.ip, token))
    }

    private suspend fun cc2Rpc(
        printer: LanPrintManager.DiscoveredPrinter,
        token: String,
        method: Int,
        params: JSONObject,
        cc2Monitor: LanPrintMonitor?,
        timeoutMs: Long,
    ): JSONObject? {
        cc2Monitor?.requestRpc(printer.ip, printer.serial, token, method, params, timeoutMs)?.let { return it }
        return oneShotCc2Rpc(printer.ip, printer.serial, token, method, params, timeoutMs)
    }

    private fun oneShotCc2Rpc(
        ip: String,
        serial: String,
        token: String,
        method: Int,
        params: JSONObject,
        timeoutMs: Long,
    ): JSONObject? {
        val clientId = "1_TL_" + (100000..999999).random()
        val requestId = "${clientId}_req"
        val responses = ConcurrentLinkedQueue<String>()
        val registrations = ConcurrentLinkedQueue<String>()
        var client: Mqtt3AsyncClient? = null
        return try {
            val auth = Mqtt3SimpleAuth.builder()
                .username(LanPrintManager.DEFAULT_MQTT_USER)
                .password(token.toByteArray(Charsets.UTF_8))
                .build()
            val c = MqttClient.builder()
                .useMqttVersion3()
                .identifier(clientId)
                .serverHost(ip)
                .serverPort(1883)
                .buildAsync()
            client = c
            c.connectWith().cleanSession(true).simpleAuth(auth).send().get(10, TimeUnit.SECONDS)
            c.subscribeWith().topicFilter("elegoo/$serial/$clientId/api_response")
                .callback { pub -> responses.add(String(pub.payloadAsBytes, Charsets.UTF_8)) }
                .send().get(8, TimeUnit.SECONDS)
            c.subscribeWith().topicFilter("elegoo/$serial/$requestId/register_response")
                .callback { pub -> registrations.add(String(pub.payloadAsBytes, Charsets.UTF_8)) }
                .send().get(8, TimeUnit.SECONDS)

            val regPayload = JSONObject().put("client_id", clientId).put("request_id", requestId).toString()
            c.publishWith().topic("elegoo/$serial/api_register")
                .payload(regPayload.toByteArray(Charsets.UTF_8))
                .send().get(8, TimeUnit.SECONDS)

            val regDeadline = System.currentTimeMillis() + 6_000
            while (System.currentTimeMillis() < regDeadline && registrations.isEmpty()) {
                Thread.sleep(150)
            }
            val regMsg = registrations.poll()
            if (regMsg != null) {
                val err = try { JSONObject(regMsg).optString("error", "") } catch (_: Exception) { "" }
                if (err.isNotEmpty() && err != "ok") return null
            }

            val id = (1000..9000).random()
            val msg = JSONObject().put("id", id).put("method", method).put("params", params).toString()
            c.publishWith().topic("elegoo/$serial/$clientId/api_request")
                .payload(msg.toByteArray(Charsets.UTF_8))
                .send().get(8, TimeUnit.SECONDS)

            val deadline = System.currentTimeMillis() + timeoutMs
            while (System.currentTimeMillis() < deadline) {
                val raw = responses.poll()
                if (raw == null) {
                    Thread.sleep(120)
                    continue
                }
                val json = try { JSONObject(raw) } catch (_: Exception) { continue }
                if (json.optInt("id", -1) == id) return json
            }
            null
        } catch (e: Exception) {
            Log.w(TAG, "CC2 one-shot RPC $method failed: ${e.message}")
            null
        } finally {
            try { client?.disconnect() } catch (_: Exception) {}
        }
    }

    private suspend fun listCc1(printer: LanPrintManager.DiscoveredPrinter): CloudResult<List<TimelapseVideo>> {
        val hist =
            LanPrintMonitorCC1.oneShotQuery(
                ip = printer.ip,
                mainboard = printer.serial,
                cmd = LanPrintMonitorCC1.CMD_GET_HISTORY,
            ) ?: return CloudResult.Err(AppStrings.get(R.string.lan_err_no_response))
        val idArr = hist.optJSONArray("HistoryData") ?: return CloudResult.Ok(emptyList())
        val ids = mutableListOf<String>()
        for (i in 0 until idArr.length()) {
            val id = idArr.optString(i, "").trim()
            if (id.isNotEmpty()) ids.add(id)
        }
        if (ids.isEmpty()) return CloudResult.Ok(emptyList())

        val collected = mutableListOf<TimelapseVideo>()
        // Query up to 40 most recent tasks in batches of 20.
        for (chunk in ids.takeLast(40).reversed().chunked(20)) {
            val reqArr = JSONArray()
            chunk.forEach { reqArr.put(it) }
            val detail =
                LanPrintMonitorCC1.oneShotQuery(
                    ip = printer.ip,
                    mainboard = printer.serial,
                    cmd = LanPrintMonitorCC1.CMD_GET_HISTORY_DETAIL,
                    data = JSONObject().put("Id", reqArr),
                ) ?: continue
            collected.addAll(parseCc1HistoryTimelapses(detail, printer.ip))
        }
        return CloudResult.Ok(collected.sortedByDescending { it.timestampSec ?: 0L })
    }

    private fun listBambu(
        printer: LanPrintManager.DiscoveredPrinter,
        accessCode: String,
    ): CloudResult<List<TimelapseVideo>> =
        when (val raw = LanPrintMonitorBambu.listTimelapseFtps(printer.ip, accessCode)) {
            is CloudResult.Err -> raw
            is CloudResult.Ok -> CloudResult.Ok(parseBambuFtpsList(raw.value))
        }

    private fun listMoonraker(
        printer: LanPrintManager.DiscoveredPrinter,
        accessCode: String,
        isSnapmakerU1: Boolean,
    ): CloudResult<List<TimelapseVideo>> {
        val port = if (printer.port in 1..65535) printer.port else PrinterProtocol.MOONRAKER.defaultPort
        val base = if (port == 80) "http://${printer.ip}" else "http://${printer.ip}:$port"
        val key = LanPrintMonitorMoonraker.sendableKey(accessCode)
        val u1 = isSnapmakerU1 || printer.model.contains("Snapmaker U1", ignoreCase = true)
        val roots = if (u1) listOf("camera", "timelapse") else listOf("timelapse")
        var lastErr: String? = null
        for (root in roots) {
            val req = Request.Builder()
                .url("$base/server/files/list?root=$root")
                .apply {
                    if (key.isNotBlank() && key != LanPrintManager.CC2_DEFAULT_TOKEN) {
                        header("X-Api-Key", key)
                    }
                }
                .build()
            try {
                httpClient.newCall(req).execute().use { resp ->
                    if (resp.isSuccessful) {
                        val json = JSONObject(resp.body?.string().orEmpty())
                        val parsed = parseMoonrakerTimelapses(json, root, base)
                        if (parsed.isNotEmpty() || root == roots.last()) {
                            return CloudResult.Ok(parsed)
                        }
                    } else if (resp.code == 404 || resp.code == 400) {
                        if (root == roots.last()) return CloudResult.Ok(emptyList())
                    } else {
                        lastErr = "HTTP ${resp.code}"
                    }
                }
            } catch (e: Exception) {
                lastErr = LanPrintManager.friendlyLanError(printer.ip, e.message ?: e.javaClass.simpleName)
            }
        }
        return CloudResult.Err(lastErr ?: AppStrings.get(R.string.lan_err_no_response))
    }

    private suspend fun listCreality(printer: LanPrintManager.DiscoveredPrinter): CloudResult<List<TimelapseVideo>> =
        when (val raw = LanPrintMonitorCreality.listVideosRaw(printer)) {
            is CloudResult.Err -> raw
            is CloudResult.Ok -> CloudResult.Ok(parseCrealityVideoList(raw.value))
        }

    private fun listOctoPrint(
        printer: LanPrintManager.DiscoveredPrinter,
        accessCode: String,
    ): CloudResult<List<TimelapseVideo>> {
        val port = if (printer.port in 1..65535) printer.port else PrinterProtocol.OCTOPRINT.defaultPort
        val base = if (port == 80) "http://${printer.ip}" else "http://${printer.ip}:$port"
        val key = LanPrintMonitorMoonraker.sendableKey(accessCode)
        val req = Request.Builder()
            .url("$base/api/timelapse")
            .apply { if (key.isNotBlank()) header("X-Api-Key", key) }
            .build()
        return try {
            httpClient.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) {
                    return CloudResult.Err("HTTP ${resp.code}")
                }
                val json = JSONObject(resp.body?.string().orEmpty())
                CloudResult.Ok(parseOctoPrintTimelapses(json, base))
            }
        } catch (e: Exception) {
            CloudResult.Err(LanPrintManager.friendlyLanError(printer.ip, e.message ?: e.javaClass.simpleName))
        }
    }

    private suspend fun listAnycubic(printer: LanPrintManager.DiscoveredPrinter): CloudResult<List<TimelapseVideo>> =
        when (val raw = LanPrintMonitorAnycubic.listVideosRaw(printer)) {
            is CloudResult.Err -> raw
            is CloudResult.Ok -> CloudResult.Ok(parseAnycubicVideoList(raw.value))
        }

    // ---------------- Parsers (internal for unit tests) ----------------

    /**
     * Parse CC2 method `1036` response (`result.history_task_list[]`).
     * `time_lapse_video_status`: 0 = none, 1 = raw frames (`picture/...`), 2 = rendered MP4 (`video/...mp4`), 3 = absent.
     */
    internal fun parseCc2HistoryTimelapses(
        reply: JSONObject,
        printerIp: String = "",
        token: String = LanPrintManager.CC2_DEFAULT_TOKEN,
    ): List<TimelapseVideo> {
        val list = reply.optJSONObject("result")?.optJSONArray("history_task_list") ?: return emptyList()
        val out = mutableListOf<TimelapseVideo>()
        for (i in 0 until list.length()) {
            val item = list.optJSONObject(i) ?: continue
            val status = item.optInt("time_lapse_video_status", 0)
            val url = item.optString("time_lapse_video_url", "").trim()
            val state =
                when {
                    status == 2 && url.isNotEmpty() -> TimelapseVideoState.READY
                    status == 1 && url.startsWith("picture/") -> TimelapseVideoState.NEEDS_RENDER
                    else -> continue
                }
            val taskId = item.optString("task_id", "").ifBlank { url }
            val taskName = item.optString("task_name", "").ifBlank { url.substringAfterLast('/') }
            val title = taskName.removeSuffix(".gcode").removeSuffix(".GCODE").ifBlank { taskName }
            val file = sanitizeLocalFilename(if (url.endsWith(".mp4", ignoreCase = true)) url else "$title.mp4", "mp4")
            val size = item.optLong("time_lapse_video_size", 0L).takeIf { it > 0L }
            val dur = item.optInt("time_lapse_video_duration", 0).takeIf { it > 0 }
            val beginTs = item.optLong("begin_time", 0L).takeIf { it > 0L }
            val endTs = item.optLong("end_time", 0L).takeIf { it > 0L }
            val ts = beginTs ?: endTs
            val printDur =
                item.optInt("print_time", 0).takeIf { it > 0 }
                    ?: item.optInt("total_time", 0).takeIf { it > 0 }
                    ?: item.optInt("cost_time", 0).takeIf { it > 0 }
                    ?: item.optInt("duration", 0).takeIf { it > 0 }
                    ?: if (beginTs != null && endTs != null && endTs > beginTs && (endTs - beginTs) < 30L * 86400L) {
                        (endTs - beginTs).toInt()
                    } else {
                        null
                    }
            val rawThumb =
                listOf("thumbnail", "thumbnail_url", "thumb_url", "preview_url", "pic_url", "image_url")
                    .firstNotNullOfOrNull { k -> item.optString(k, "").trim().takeIf { it.isNotEmpty() } }
            val thumbUrl =
                rawThumb?.let { raw ->
                    when {
                        raw.startsWith("http://", true) || raw.startsWith("https://", true) -> raw
                        printerIp.isNotBlank() && raw.startsWith("/") -> "http://$printerIp$raw"
                        printerIp.isNotBlank() ->
                            "http://$printerIp/download?X-Token=${percentEncodeRfc3986(token)}&file_name=${percentEncodeRfc3986(raw)}"
                        else -> null
                    }
                }
            out.add(
                TimelapseVideo(
                    id = taskId,
                    title = title,
                    filename = file,
                    remotePath = url,
                    sizeBytes = size,
                    durationSec = dur,
                    printDurationSec = printDur,
                    timestampSec = ts,
                    thumbnailUrl = thumbUrl,
                    state = state,
                    canDelete = false,
                ),
            )
        }
        return out.sortedByDescending { it.timestampSec ?: 0L }
    }

    /**
     * Parse CC1 SDCP `Cmd 321` inner `Data` (`HistoryDetailList[]`).
     * `TimeLapseVideoStatus`: 0 = not shot, 1 = exists, 2 = deleted, 3 = generating, 4 = failed.
     */
    internal fun parseCc1HistoryTimelapses(
        detailData: JSONObject,
        printerIp: String = "",
    ): List<TimelapseVideo> {
        val list = detailData.optJSONArray("HistoryDetailList") ?: return emptyList()
        val out = mutableListOf<TimelapseVideo>()
        for (i in 0 until list.length()) {
            val item = list.optJSONObject(i) ?: continue
            val st = item.optInt("TimeLapseVideoStatus", 0)
            val url = item.optString("TimeLapseVideoUrl", "").trim()
            val state =
                when {
                    st == 1 && url.isNotEmpty() -> TimelapseVideoState.READY
                    st == 3 -> TimelapseVideoState.RENDERING
                    else -> continue
                }
            val taskId = item.optString("TaskId", "").ifBlank { url }
            val taskName = item.optString("TaskName", "").ifBlank { url.substringAfterLast('/') }
            val title = taskName.removeSuffix(".gcode").removeSuffix(".GCODE").ifBlank { taskName }
            val file = sanitizeLocalFilename(url.substringAfterLast('/').ifBlank { "$title.mp4" }, "mp4")
            val beginTs = item.optLong("BeginTime", 0L).takeIf { it > 0L }
            val endTs = item.optLong("EndTime", 0L).takeIf { it > 0L }
            val ts = beginTs ?: endTs
            val printDur =
                item.optInt("TotalTime", 0).takeIf { it > 0 }
                    ?: item.optInt("PrintTime", 0).takeIf { it > 0 }
                    ?: if (beginTs != null && endTs != null && endTs > beginTs && (endTs - beginTs) < 30L * 86400L) {
                        (endTs - beginTs).toInt()
                    } else {
                        null
                    }
            val rawThumb =
                listOf("Thumbnail", "PreviewUrl", "ThumbUrl")
                    .firstNotNullOfOrNull { k -> item.optString(k, "").trim().takeIf { it.isNotEmpty() } }
            val thumbUrl =
                rawThumb?.let { raw ->
                    if (raw.startsWith("http://", true) || raw.startsWith("https://", true)) raw
                    else if (printerIp.isNotBlank()) resolveCc1Url(printerIp, raw)
                    else null
                }
            out.add(
                TimelapseVideo(
                    id = taskId,
                    title = title,
                    filename = file,
                    remotePath = url,
                    printDurationSec = printDur,
                    timestampSec = ts,
                    thumbnailUrl = thumbUrl,
                    state = state,
                    canDelete = false,
                ),
            )
        }
        return out
    }

    /** Parse Bambu FTPS `LIST /timelapse` Unix directory listing output. */
    internal fun parseBambuFtpsList(listing: String): List<TimelapseVideo> {
        val out = mutableListOf<TimelapseVideo>()
        // Standard Unix ls -l: -rw-r--r-- 1 root root 1234567 Dec 30 12:34 video_name.avi
        val lsRegex = Regex("""^([\-dDl])[\w\-]{9}\s+\d+\s+\S+\s+\S+\s+(\d+)\s+\w+\s+\d+\s+[\d:]+\s+(.+)$""")
        for (rawLine in listing.lines()) {
            val line = rawLine.trim()
            if (line.isEmpty() || line.startsWith("total ", ignoreCase = true)) continue
            val m = lsRegex.matchEntire(line)
            val name: String
            val size: Long?
            if (m != null) {
                if (m.groupValues[1] != "-") continue // skip directories/symlinks
                size = m.groupValues[2].toLongOrNull()?.takeIf { it > 0L }
                name = m.groupValues[3].trim()
            } else {
                // Fallback for NLST-like plain filenames
                name = line
                size = null
            }
            if (!isVideoFilename(name)) continue
            val cleanName = name.substringAfterLast('/')
            val title = cleanName.substringBeforeLast('.')
            out.add(
                TimelapseVideo(
                    id = "/timelapse/$cleanName",
                    title = title,
                    filename = sanitizeLocalFilename(cleanName, "avi"),
                    remotePath = "/timelapse/$cleanName",
                    sizeBytes = size,
                    state = TimelapseVideoState.READY,
                    canDelete = true,
                ),
            )
        }
        return out.sortedByDescending { it.filename }
    }

    /** Parse Moonraker `/server/files/list?root=<root>` response (`result[]`), matching `.jpg`/`.png` sidecar thumbnails. */
    internal fun parseMoonrakerTimelapses(
        json: JSONObject,
        root: String,
        baseUrl: String = "",
    ): List<TimelapseVideo> {
        val arr = json.optJSONArray("result") ?: return emptyList()
        val imageExts = setOf("jpg", "jpeg", "png", "webp")
        val sidecarThumbs = mutableMapOf<String, String>()
        for (i in 0 until arr.length()) {
            val item = arr.optJSONObject(i) ?: continue
            val path = item.optString("path", "").trim()
            if (path.isEmpty()) continue
            val ext = path.substringAfterLast('.', "").lowercase()
            if (ext in imageExts) {
                sidecarThumbs[path.substringBeforeLast('.')] = path
            }
        }
        val out = mutableListOf<TimelapseVideo>()
        for (i in 0 until arr.length()) {
            val item = arr.optJSONObject(i) ?: continue
            val path = item.optString("path", "").trim()
            if (path.isEmpty() || !isVideoFilename(path)) continue
            val size = item.optLong("size", 0L).takeIf { it > 0L }
            val modified = item.optDouble("modified", 0.0).takeIf { it > 0.0 }?.toLong()
            val printDur = item.optDouble("print_duration", 0.0).takeIf { it > 0.0 }?.toInt()
            val cleanName = path.substringAfterLast('/')
            val title = cleanName.substringBeforeLast('.')
            val thumbPath = sidecarThumbs[path.substringBeforeLast('.')]
            val thumbUrl =
                if (thumbPath != null && baseUrl.isNotBlank()) {
                    "$baseUrl/server/files/$root/${encodePathSegments(thumbPath)}"
                } else {
                    null
                }
            out.add(
                TimelapseVideo(
                    id = "$root/$path",
                    title = title,
                    filename = sanitizeLocalFilename(cleanName, "mp4"),
                    remotePath = "$root/$path",
                    sizeBytes = size,
                    printDurationSec = printDur,
                    timestampSec = modified,
                    thumbnailUrl = thumbUrl,
                    state = TimelapseVideoState.READY,
                    canDelete = true,
                ),
            )
        }
        return out.sortedByDescending { it.timestampSec ?: 0L }
    }

    /** Parse OctoPrint `GET /api/timelapse` response (`files[]`). */
    internal fun parseOctoPrintTimelapses(
        json: JSONObject,
        baseUrl: String = "",
    ): List<TimelapseVideo> {
        val arr = json.optJSONArray("files") ?: return emptyList()
        val out = mutableListOf<TimelapseVideo>()
        for (i in 0 until arr.length()) {
            val item = arr.optJSONObject(i) ?: continue
            val name = item.optString("name", "").trim()
            if (name.isEmpty()) continue
            val url = item.optString("url", "").trim().ifBlank { "/downloads/timelapse/$name" }
            val bytes = item.optLong("bytes", 0L).takeIf { it > 0L }
            val ts = item.optLong("timestamp", 0L).takeIf { it > 0L }
            val rawThumb = item.optString("thumbnail", "").trim().takeIf { it.isNotEmpty() }
            val thumbUrl =
                rawThumb?.let { raw ->
                    if (raw.startsWith("http://", true) || raw.startsWith("https://", true)) raw
                    else if (baseUrl.isNotBlank()) "$baseUrl${if (raw.startsWith("/")) raw else "/$raw"}"
                    else null
                }
            val title = name.substringBeforeLast('.')
            out.add(
                TimelapseVideo(
                    id = name,
                    title = title,
                    filename = sanitizeLocalFilename(name, "mp4"),
                    remotePath = url,
                    sizeBytes = bytes,
                    timestampSec = ts,
                    thumbnailUrl = thumbUrl,
                    state = TimelapseVideoState.READY,
                    canDelete = true,
                ),
            )
        }
        return out
    }

    /** Parse Creality OS `elapseVideoList` payload (array of objects, array of strings, or semicolon/comma string). */
    internal fun parseCrealityVideoList(payload: Any): List<TimelapseVideo> {
        val out = mutableListOf<TimelapseVideo>()
        fun addEntry(rawName: String, size: Long? = null, ts: Long? = null) {
            val trimmed = rawName.trim()
            if (trimmed.isEmpty() || !isVideoFilename(trimmed)) return
            val clean = trimmed.substringAfterLast('/')
            val title = clean.substringBeforeLast('.')
            val parsedTs = ts ?: title.toLongOrNull()?.takeIf { it > 1_000_000_000L }
            out.add(
                TimelapseVideo(
                    id = trimmed,
                    title = title,
                    filename = sanitizeLocalFilename(clean, "mp4"),
                    remotePath = trimmed,
                    sizeBytes = size,
                    timestampSec = parsedTs,
                    state = TimelapseVideoState.READY,
                    canDelete = true,
                ),
            )
        }
        when (payload) {
            is JSONArray -> {
                for (i in 0 until payload.length()) {
                    val el = payload.opt(i)
                    when (el) {
                        is String -> addEntry(el)
                        is JSONObject -> {
                            val name =
                                el.optString("filename", "")
                                    .ifBlank { el.optString("name", "") }
                                    .ifBlank { el.optString("path", "") }
                                    .ifBlank { el.optString("video", "") }
                            val size = el.optLong("size", 0L).takeIf { it > 0L }
                                ?: el.optLong("fileSize", 0L).takeIf { it > 0L }
                            val ts = el.optLong("time", 0L).takeIf { it > 0L }
                                ?: el.optLong("createTime", 0L).takeIf { it > 0L }
                            addEntry(name, size, ts)
                        }
                    }
                }
            }
            is String -> {
                for (part in payload.split(',', ';', '\n')) {
                    // Creality sometimes sends `name:size:time` colon-delimited records.
                    val name = part.substringBefore(':').trim()
                    addEntry(name)
                }
            }
        }
        return out.sortedByDescending { it.timestampSec ?: 0L }
    }

    /** Parse Anycubic LAN `file/listVideo` response (`data.records[]`). */
    internal fun parseAnycubicVideoList(root: JSONObject): List<TimelapseVideo> {
        val records = root.optJSONObject("data")?.optJSONArray("records") ?: return emptyList()
        val out = mutableListOf<TimelapseVideo>()
        for (i in 0 until records.length()) {
            val item = records.optJSONObject(i) ?: continue
            val filename = item.optString("filename", "").trim()
            if (filename.isEmpty()) continue
            val mainFile = item.optString("main_file_name", "").trim()
            val title = (mainFile.ifBlank { filename }).substringBeforeLast('.')
            val size = item.optLong("fileSize", 0L).takeIf { it > 0L }
            val duration = item.optInt("duration", 0).takeIf { it > 0 }
            val created = item.optLong("createTime", 0L).takeIf { it > 0L }
            out.add(
                TimelapseVideo(
                    id = item.optString("fileKey", "").ifBlank { filename },
                    title = title,
                    filename = sanitizeLocalFilename(filename, "mp4"),
                    remotePath = filename,
                    sizeBytes = size,
                    durationSec = duration,
                    timestampSec = created,
                    state = TimelapseVideoState.PRINTER_ONLY,
                    canDelete = true,
                ),
            )
        }
        return out.sortedByDescending { it.timestampSec ?: 0L }
    }

    // ---------------- HTTP downloaders ----------------

    internal fun resolveCc1Url(ip: String, rawUrl: String): String {
        val trimmed = rawUrl.trim()
        if (trimmed.startsWith("http://", ignoreCase = true) || trimmed.startsWith("https://", ignoreCase = true)) {
            return trimmed
        }
        val path = if (trimmed.startsWith("/")) trimmed else "/$trimmed"
        return "http://$ip$path"
    }

    private fun httpDownload(
        url: String,
        headers: Map<String, String>,
        destFile: File,
        expectedBytes: Long?,
        busyOn500: Boolean,
        onProgress: (Long, Long?) -> Unit,
    ): CloudResult<File> {
        val req = Request.Builder()
            .url(url)
            .apply { headers.forEach { (k, v) -> header(k, v) } }
            .build()
        return try {
            httpClient.newCall(req).execute().use { resp ->
                if (busyOn500 && resp.code == 500) {
                    return CloudResult.Err(AppStrings.get(R.string.tl_err_printer_busy_download))
                }
                if (!resp.isSuccessful) {
                    return CloudResult.Err("HTTP ${resp.code}")
                }
                val body = resp.body ?: return CloudResult.Err(AppStrings.get(R.string.tl_err_empty_video))
                val total = body.contentLength().takeIf { it > 0L } ?: expectedBytes
                destFile.parentFile?.mkdirs()
                val tmp = File(destFile.parentFile, "${destFile.name}.part")
                var read = 0L
                body.byteStream().use { ins ->
                    tmp.outputStream().use { out ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = ins.read(buf)
                            if (n < 0) break
                            out.write(buf, 0, n)
                            read += n
                            onProgress(read, total)
                        }
                        out.flush()
                    }
                }
                if (read <= 0L) {
                    tmp.delete()
                    return CloudResult.Err(AppStrings.get(R.string.tl_err_empty_video))
                }
                if (destFile.exists()) destFile.delete()
                if (!tmp.renameTo(destFile)) {
                    tmp.copyTo(destFile, overwrite = true)
                    tmp.delete()
                }
                CloudResult.Ok(destFile)
            }
        } catch (e: Exception) {
            CloudResult.Err(e.message ?: e.javaClass.simpleName)
        }
    }

    /**
     * Raw HTTP/1.1 downloader for Elegoo CC2 `:80/download`.
     *
     * Stock CC2 firmware (`libhv/1.3.4`) has two quirks measured in `CC2_PROTOCOL.md`:
     *  1. Responses carry **both** `Content-Length` and `Transfer-Encoding: chunked` while the body
     *     is chunk-framed — strict HTTP parsers reject this as malformed. We follow RFC 9112 §6.3
     *     (prefer chunked framing, use `Content-Length` only as the progress total).
     *  2. Missing/deleted files or requests made while printing produce silence instead of HTTP 404.
     *     We bound the response-header read with [headerTimeoutMs] (default 6 s) so stale entries
     *     fail fast with a clear message.
     */
    internal fun cc2HttpDownload(
        host: String,
        port: Int = 80,
        token: String,
        remotePath: String,
        destFile: File,
        expectedBytes: Long? = null,
        headerTimeoutMs: Int = 6_000,
        bodyTimeoutMs: Int = 20_000,
        onProgress: (Long, Long?) -> Unit = { _, _ -> },
    ): CloudResult<Unit> {
        val encodedName = percentEncodeRfc3986(remotePath)
        val encodedToken = percentEncodeRfc3986(token)
        val path = "/download?X-Token=$encodedToken&file_name=$encodedName"
        val socket = Socket()
        return try {
            socket.connect(InetSocketAddress(host, port), 5_000)
            socket.soTimeout = headerTimeoutMs
            val hostHeader = if (port == 80) host else "$host:$port"
            val req = "GET $path HTTP/1.1\r\nHost: $hostHeader\r\nConnection: close\r\n\r\n"
            socket.getOutputStream().write(req.toByteArray(Charsets.US_ASCII))
            socket.getOutputStream().flush()

            val ins = BufferedInputStream(socket.getInputStream(), 64 * 1024)
            val statusLine = readAsciiLine(ins)
                ?: return CloudResult.Err(AppStrings.get(R.string.tl_err_video_missing_or_busy))
            val statusCode = statusLine.split(' ').getOrNull(1)?.toIntOrNull() ?: 0
            val headers = mutableMapOf<String, String>()
            while (true) {
                val line = readAsciiLine(ins) ?: break
                if (line.isEmpty()) break
                val colon = line.indexOf(':')
                if (colon > 0) {
                    val key = line.substring(0, colon).trim().lowercase()
                    val value = line.substring(colon + 1).trim()
                    headers[key] = if (headers.containsKey(key)) "${headers[key]}, $value" else value
                }
            }
            if (statusCode != 200) {
                return CloudResult.Err(
                    if (statusCode == 404) AppStrings.get(R.string.tl_err_video_missing_or_busy)
                    else "HTTP $statusCode",
                )
            }

            socket.soTimeout = bodyTimeoutMs
            val contentLength = headers["content-length"]?.toLongOrNull()?.takeIf { it > 0L }
            val isChunked = headers["transfer-encoding"]?.contains("chunked", ignoreCase = true) == true
            val progressTotal = contentLength ?: expectedBytes

            destFile.parentFile?.mkdirs()
            val tmp = File(destFile.parentFile, "${destFile.name}.part")
            var written = 0L
            tmp.outputStream().use { out ->
                if (isChunked) {
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val sizeLine = readAsciiLine(ins) ?: break
                        val hex = sizeLine.substringBefore(';').trim()
                        if (hex.isEmpty()) continue
                        val chunkSize = hex.toLongOrNull(16)
                            ?: throw java.io.IOException("Invalid chunk size: $hex")
                        if (chunkSize == 0L) break
                        var remaining = chunkSize
                        while (remaining > 0L) {
                            val toRead = minOf(buf.size.toLong(), remaining).toInt()
                            val n = ins.read(buf, 0, toRead)
                            if (n < 0) throw java.io.EOFException("Truncated chunked body")
                            out.write(buf, 0, n)
                            remaining -= n
                            written += n
                            onProgress(written, progressTotal)
                        }
                        // Consume trailing CRLF after each chunk.
                        readAsciiLine(ins)
                    }
                } else {
                    val buf = ByteArray(64 * 1024)
                    var remaining = contentLength
                    while (remaining == null || remaining > 0L) {
                        val toRead = if (remaining != null) minOf(buf.size.toLong(), remaining).toInt() else buf.size
                        val n = ins.read(buf, 0, toRead)
                        if (n < 0) break
                        out.write(buf, 0, n)
                        written += n
                        if (remaining != null) remaining -= n
                        onProgress(written, progressTotal)
                    }
                }
                out.flush()
            }
            if (written <= 0L) {
                tmp.delete()
                return CloudResult.Err(AppStrings.get(R.string.tl_err_empty_video))
            }
            if (destFile.exists()) destFile.delete()
            if (!tmp.renameTo(destFile)) {
                tmp.copyTo(destFile, overwrite = true)
                tmp.delete()
            }
            CloudResult.Ok(Unit)
        } catch (_: SocketTimeoutException) {
            CloudResult.Err(AppStrings.get(R.string.tl_err_video_missing_or_busy))
        } catch (e: Exception) {
            CloudResult.Err(LanPrintManager.friendlyLanError(host, e.message ?: e.javaClass.simpleName))
        } finally {
            try { socket.close() } catch (_: Exception) {}
        }
    }

    private fun readAsciiLine(ins: InputStream): String? {
        val baos = ByteArrayOutputStream(64)
        var gotAny = false
        while (true) {
            val b = ins.read()
            if (b < 0) return if (gotAny) baos.toString("US-ASCII").trimEnd('\r') else null
            gotAny = true
            if (b == '\n'.code) return baos.toString("US-ASCII").trimEnd('\r')
            baos.write(b)
        }
    }
}
