package world.yemyat.slicepilot.cloud

import android.util.Base64
import android.util.Log
import io.agora.rtm.ErrorInfo
import io.agora.rtm.MessageEvent
import io.agora.rtm.PublishOptions
import io.agora.rtm.ResultCallback
import io.agora.rtm.RtmClient
import io.agora.rtm.RtmConfig
import io.agora.rtm.RtmConstants
import io.agora.rtm.RtmEventListener
import io.agora.rtm.SubscribeOptions
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import world.yemyat.slicepilot.BuildConfig
import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.tracking.EventNotifier

/**
 * Cloud printing via Elegoo's matrix cloud:
 *  1. OSS upload of the sliced G-code (HTTP).
 *  2. Agora RTM commands to the printer (download file + start print).
 *
 * Mirrors ELEGOO's open-source elegoo-link cloud flow.
 */
class CloudPrintManager(private val cloud: ElegooCloudClient) {

    private class PendingRequest {
        val latch = CountDownLatch(1)
        @Volatile var ok = false
        @Volatile var error = ""
        @Volatile var result: JSONObject? = null
    }

    private data class Res(val ok: Boolean, val message: String, val result: JSONObject? = null)

    private val rtmMutex = Mutex()
    @Volatile private var client: RtmClient? = null
    @Volatile private var currentRtmUser: String? = null
    @Volatile private var currentRtmToken: String? = null
    private val subscribedChannels = ConcurrentHashMap.newKeySet<String>()
    @Volatile private var cachedCred: ElegooCloudClient.AgoraCredential? = null
    @Volatile private var cachedCredAtMs: Long = 0L
    private val pending = ConcurrentHashMap<Int, PendingRequest>()
    private val requestCounter = AtomicInteger(1000)

    /** The last [askOnce] got no answer, so the next one logs in again. */
    @Volatile private var connectionLost = false

    @Volatile private var download: PrinterDownload? = null
    private val downloadMutex = Mutex()

    private val listener = object : RtmEventListener {
        override fun onMessageEvent(event: MessageEvent) {
            val content = when (val data = event.message?.data) {
                is String -> data
                is ByteArray -> String(data, Charsets.UTF_8)
                null -> return
                else -> data.toString()
            }
            handleMessage(content)
        }
    }

    private fun handleMessage(content: String) {
        android.util.Log.i("CloudPrint", "rtm rx: ${content.take(400)}")
        val json = try {
            JSONObject(content)
        } catch (_: Exception) {
            return
        }
        val method = json.optInt("method", -1)
        if (method == 6006) {
            json.optJSONObject("result")?.let { download?.onMessage(it) }
            return
        }
        val id = json.optInt("id", -1)
        if (id < 0) return
        val p = pending[id] ?: return
        val result = json.optJSONObject("result")
        val code =
            when {
                result == null -> -1
                result.has("error_code") -> result.optInt("error_code", -1)
                result.has("code") -> result.optInt("code", 0)
                else -> 0
            }
        p.result = result
        p.ok = code == 0
        if (!p.ok) {
            p.error = result?.optString("error_msg", "").orEmpty()
            if (p.error.isBlank()) {
                p.error = json.optString("message", "").ifBlank { friendlyErrorCode(code) }
            }
        }
        p.latch.countDown()
    }

    suspend fun print(
        printer: CloudPrinter,
        gcode: File,
        slots: List<PrintSlot> = emptyList(),
        bedLeveling: Boolean = false,
        onStatus: (String) -> Unit,
    ): CloudResult<Unit> =
        withContext(Dispatchers.IO) {
            try {
                Log.i(TAG, "print start: printer=${printer.name} file=${gcode.name} size=${gcode.length()}")
                if (!gcode.exists()) return@withContext CloudResult.Err(AppStrings.get(R.string.cl_sliced_file_not_found))
                if (gcode.length() <= 0L) return@withContext CloudResult.Err(AppStrings.get(R.string.cl_sliced_gcode_empty))
                onStatus(AppStrings.get(R.string.cl_status_requesting_cloud_credentials))
                val cred = when (val r = cloud.getAgoraCredential()) {
                    is CloudResult.Ok -> r.value
                    is CloudResult.Err -> return@withContext CloudResult.Err(r.message)
                }
                Log.i(TAG, "Cloud credential acquired for user ${cred.rtmUserId}")
                ensureConnected(cred)

                val md5Hex = md5Hex(gcode)
                val md5B64 = md5Base64(gcode)
                val ext = gcode.extension.ifBlank { "gcode" }.lowercase()
                val serial = printer.id
                val serverName = "${cred.userId.takeLast(6)}_${serial.takeLast(6)}_${md5Hex}.$ext"
                val originalName = gcode.name

                onStatus(AppStrings.get(R.string.cl_status_uploading_gcode))
                val oss = when (val r = cloud.getOssEntrypoint(serverName, md5B64)) {
                    is CloudResult.Ok -> r.value
                    is CloudResult.Err -> return@withContext CloudResult.Err(r.message)
                }
                when (val r = cloud.uploadToOss(oss.entrypoint, gcode, md5B64)) {
                    is CloudResult.Ok -> {}
                    is CloudResult.Err -> return@withContext CloudResult.Err(r.message)
                }

                val channel = cred.userId + serial
                client?.let { subscribeChannel(it, channel) }
                onStatus(AppStrings.get(R.string.cl_status_sending_to_printer))

                // An earlier print can have left a file of the same name on the printer.
                val oldCopy = cloud.printerFileCreateTime(serial, originalName)
                val task =
                    PrinterDownload(
                        taskId = serial,
                        send = { method, params, timeoutMs ->
                            val res = send(channel, method, params, timeoutMs)
                            Log.i(TAG, "command($method) result ok=${res.ok} msg=${res.message}")
                            if (res.ok) null else res.message
                        },
                        reconnect = { error -> reconnect(printer, error) },
                        machineStatus = {
                            askOnce(printer, LanPrintMonitor.METHOD_GET_STATUS, JSONObject())
                                ?.optJSONObject("machine_status")
                                ?.optInt("status", -1)
                                ?.takeIf { it >= 0 }
                        },
                        fileArrived = {
                            val copy = oldCopy?.let { cloud.printerFileCreateTime(serial, originalName) }
                            Log.i(TAG, "printer went quiet, file created: before=$oldCopy now=$copy")
                            copy != null && copy != 0L && copy != oldCopy
                        },
                        onProgress = { percent ->
                            onStatus(
                                if (percent == null) {
                                    AppStrings.get(R.string.cl_status_printer_downloading)
                                } else {
                                    AppStrings.get(R.string.cl_status_printer_downloading_percent, percent)
                                },
                            )
                        },
                    )
                val outcome =
                    // A cancelled print still calls its download off, which must not hit this one.
                    downloadMutex.withLock {
                        download = task
                        ensureActive()
                        task.run(originalName, oss.accessUrl, md5Hex)
                    }
                when (outcome) {
                    PrinterDownload.Outcome.Done -> {}
                    PrinterDownload.Outcome.TimedOut ->
                        return@withContext CloudResult.Err(AppStrings.get(R.string.cl_printer_download_timed_out))
                    is PrinterDownload.Outcome.Refused ->
                        return@withContext CloudResult.Err(AppStrings.get(R.string.cl_download_request_failed, outcome.message))
                    is PrinterDownload.Outcome.Busy -> {
                        EventNotifier.trackEvent("cloud_printer_busy", mapOf("state" to (outcome.machineStatus ?: -1)))
                        return@withContext CloudResult.Err(busyMessage(outcome.machineStatus))
                    }
                    is PrinterDownload.Outcome.Failed ->
                        return@withContext CloudResult.Err(AppStrings.get(R.string.cl_printer_download_failed_status, outcome.status))
                }

                ensureActive()
                StockPartSkip.sent(originalName, StockPartSkip.read(gcode))
                onStatus(AppStrings.get(R.string.cl_status_starting_print))
                val startParams =
                    JSONObject()
                        .put("storage_media", "local")
                        .put("filename", originalName)
                        .put("config", buildCc2StartPrintConfig(slots, bedLeveling))
                when (val error = task.startPrint(startParams)) {
                    null -> CloudResult.Ok(Unit)
                    else -> CloudResult.Err(AppStrings.get(R.string.cl_start_print_failed, error))
                }
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.e(TAG, "print failed", e)
                CloudResult.Err(e.message ?: "print failed")
            }
        }

    /**
     * Cloud print control (pause 1021 / stop 1022 / resume 1023 / light 1029 / temps / fans)
     * over Agora RTM, verified against the Elegoo Matrix app. Automatically re-logs into RTM
     * once if the cached connection or token went stale.
     */
    suspend fun control(
        printer: CloudPrinter,
        method: Int,
        params: JSONObject = JSONObject(),
    ): CloudResult<Unit> =
        withContext(Dispatchers.IO) {
            try {
                for (attempt in 0..1) {
                    val forceRefresh = attempt > 0
                    val cred = when (val r = getCredential(forceRefresh)) {
                        is CloudResult.Ok -> r.value
                        is CloudResult.Err -> return@withContext CloudResult.Err(r.message)
                    }
                    ensureLoggedIn(cred, forceReconnect = forceRefresh)
                    val c = client ?: return@withContext CloudResult.Err("RTM not connected")
                    val channel = cred.userId + printer.id
                    subscribeChannel(c, channel)
                    val res = send(channel, method, params, 15_000)
                    if (res.ok) return@withContext CloudResult.Ok(Unit)
                    if (attempt == 0 && isRtmTransportError(res.message)) {
                        Log.w(TAG, "control($method) transport error (${res.message}), reconnecting RTM")
                        cachedCred = null
                        continue
                    }
                    return@withContext CloudResult.Err(res.message)
                }
                CloudResult.Err("control failed")
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.e(TAG, "control($method) failed", e)
                cachedCred = null
                CloudResult.Err(e.message ?: "control failed")
            }
        }

    /** Skips a part of the running print through its file, see [StockPartSkip]. [shown] is its last known status. */
    suspend fun skipPart(
        printer: CloudPrinter,
        shown: PrintStatus,
        name: String,
    ): LanPrintMonitor.SkipResult =
        withContext(Dispatchers.IO) {
            // Asked from the printer itself: what the cloud reports can be too old to answer a question in time.
            var now: PrintStatus? = shown
            var known = shown
            PartSkipper(
                status = { now },
                refresh = {
                    now = askOnce(printer, LanPrintMonitor.METHOD_GET_STATUS, JSONObject())?.let { LanPrintMonitor.mergePrintStatus(known, it) }
                    now?.let { known = it }
                },
                setNozzle = { askOnce(printer, 1028, JSONObject().put("extruder", it)) },
            ).skip(StockPartSkip.planFor(shown), name)
        }

    /** Sends a command once, without the second try of [control]. Null when the printer refused it or didn't answer. */
    private suspend fun askOnce(
        printer: CloudPrinter,
        method: Int,
        params: JSONObject,
    ): JSONObject? =
        try {
            val lost = connectionLost
            when (val cred = getCredential(forceRefresh = lost)) {
                is CloudResult.Err -> null
                is CloudResult.Ok -> {
                    ensureLoggedIn(cred.value, forceReconnect = lost)
                    connectionLost = false
                    val channel = cred.value.userId + printer.id
                    client?.let { subscribeChannel(it, channel) }
                    val sentAt = System.nanoTime()
                    val res = send(channel, method, params, ASK_TIMEOUT_MS)
                    val target = res.result?.optJSONObject("extruder")?.opt("target")
                    Log.i(TAG, "ask: $method $params ok=${res.ok} ${res.message} target=$target after ${(System.nanoTime() - sentAt) / 1_000_000} ms")
                    connectionLost = !res.ok && isRtmTransportError(res.message)
                    res.result?.takeIf { res.ok }
                }
            }
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "ask: $method failed: ${e.message}")
            connectionLost = true
            null
        }

    /**
     * Publish raw RTM text wrapped in the FDM command envelope, Matrix
     * `ElegooRtmHelper.rtcSwitch` style: `{id, method: 1054, params: {action: …}}`.
     * The printer daemon ignores bare payloads (camera never published its
     * RTC stream until the handshake arrived as method 1054).
     */
    suspend fun publishRaw(printer: CloudPrinter, payload: JSONObject): CloudResult<Unit> =
        withContext(Dispatchers.IO) {
            try {
                for (attempt in 0..1) {
                    val forceRefresh = attempt > 0
                    val cred = when (val r = getCredential(forceRefresh)) {
                        is CloudResult.Ok -> r.value
                        is CloudResult.Err -> return@withContext CloudResult.Err(r.message)
                    }
                    ensureLoggedIn(cred, forceReconnect = forceRefresh)
                    val c = client ?: return@withContext CloudResult.Err("RTM not connected")
                    val channel = cred.userId + printer.id
                    subscribeChannel(c, channel)
                    val envelope = JSONObject()
                        .put("id", requestCounter.incrementAndGet())
                        .put("method", 1054)
                        .put("params", payload)
                    val options = PublishOptions().apply {
                        customType = "PlainText"
                        setChannelType(RtmConstants.RtmChannelType.USER)
                    }
                    val done = CountDownLatch(1)
                    var err: String? = null
                    c.publish(channel, envelope.toString(), options, object : ResultCallback<Void> {
                        override fun onSuccess(info: Void?) { done.countDown() }
                        override fun onFailure(e: ErrorInfo) { err = e.toString(); done.countDown() }
                    })
                    val result =
                        when {
                            !done.await(10, TimeUnit.SECONDS) -> CloudResult.Err("publish timed out")
                            err != null -> CloudResult.Err(friendlyRtmError(err!!))
                            else -> CloudResult.Ok(Unit)
                        }
                    if (result is CloudResult.Ok) return@withContext result
                    if (attempt == 0 && !isPrinterOfflineError((result as CloudResult.Err).message)) {
                        Log.w(TAG, "publishRaw failed (${result.message}), reconnecting RTM")
                        cachedCred = null
                        continue
                    }
                    return@withContext result
                }
                CloudResult.Err("publish failed")
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                cachedCred = null
                CloudResult.Err(e.message ?: "publish failed")
            }
        }

    private suspend fun getCredential(forceRefresh: Boolean = false): CloudResult<ElegooCloudClient.AgoraCredential> {
        val cached = cachedCred
        val now = System.currentTimeMillis()
        if (!forceRefresh && cached != null && now - cachedCredAtMs < CRED_TTL_MS) {
            return CloudResult.Ok(cached)
        }
        return when (val r = cloud.getAgoraCredential()) {
            is CloudResult.Ok -> {
                cachedCred = r.value
                cachedCredAtMs = System.currentTimeMillis()
                r
            }
            is CloudResult.Err -> r
        }
    }

    /** Logs into RTM again if [error] is a failed connection: null when that worked, else what to report. */
    private suspend fun reconnect(printer: CloudPrinter, error: String): String? {
        if (!isRtmTransportError(error)) return error
        Log.w(TAG, "transport error ($error), reconnecting RTM")
        val cred = when (val r = getCredential(forceRefresh = true)) {
            is CloudResult.Ok -> r.value
            is CloudResult.Err -> return r.message
        }
        ensureLoggedIn(cred, forceReconnect = true)
        client?.let { subscribeChannel(it, cred.userId + printer.id) }
        return null
    }

    private fun slotMapJson(slots: List<PrintSlot>): JSONArray = JSONArray().apply {
        slots.forEach { put(JSONObject().put("t", it.t).put("canvas_id", it.canvasId).put("tray_id", it.trayId)) }
    }

    private fun send(channel: String, method: Int, params: JSONObject, timeoutMs: Long): Res {
        val c = client ?: return Res(false, "RTM not connected")
        val id = requestCounter.incrementAndGet()
        val pendingRequest = PendingRequest()
        pending[id] = pendingRequest
        val payload = JSONObject()
            .put("id", id)
            .put("method", method)
            .put("params", params)
            .toString()
        Log.i(TAG, "rtm tx: $payload")

        val published = CountDownLatch(1)
        var publishError: String? = null
        val options = PublishOptions().apply {
            customType = "PlainText"
            setChannelType(RtmConstants.RtmChannelType.USER)
        }
        try {
            c.publish(channel, payload, options, object : ResultCallback<Void> {
                override fun onSuccess(responseInfo: Void?) { published.countDown() }
                override fun onFailure(errorInfo: ErrorInfo) {
                    publishError = errorInfo.toString()
                    published.countDown()
                }
            })
        } catch (e: Exception) {
            pending.remove(id)
            return Res(false, e.message ?: "publish failed")
        }
        if (!published.await(10, TimeUnit.SECONDS)) {
            pending.remove(id)
            return Res(false, "publish timed out")
        }
        publishError?.let {
            pending.remove(id)
            return Res(false, friendlyRtmError(it))
        }
        val got = try {
            pendingRequest.latch.await(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            false
        }
        pending.remove(id)
        return if (!got) Res(false, "printer response timed out") else Res(pendingRequest.ok, pendingRequest.error, pendingRequest.result)
    }

    /**
     * Ensure RTM is logged in with [cred] before starting Agora RTC camera streaming,
     * so `publishRaw(action="start")` does not trigger an RTM reconnect while RTC is
     * actively initializing over shared `libaosl.so`.
     */
    suspend fun ensureConnected(cred: ElegooCloudClient.AgoraCredential) =
        withContext(Dispatchers.IO) {
            try {
                cachedCred = cred
                cachedCredAtMs = System.currentTimeMillis()
                ensureLoggedIn(cred, forceReconnect = false)
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "RTM pre-connect failed: ${e.message}")
            }
        }

    private suspend fun ensureLoggedIn(
        cred: ElegooCloudClient.AgoraCredential,
        forceReconnect: Boolean = false,
    ) =
        rtmMutex.withLock {
            val existing = client
            val action =
                decideRtmSessionAction(
                    hasClient = existing != null,
                    currentUser = currentRtmUser,
                    currentToken = currentRtmToken,
                    targetUser = cred.rtmUserId,
                    targetToken = cred.rtmToken,
                    forceReconnect = forceReconnect,
                )

            if (action == RtmSessionAction.REUSE) {
                return@withLock
            }

            if (action == RtmSessionAction.RENEW_TOKEN && existing != null) {
                val latch = CountDownLatch(1)
                var renewErr: String? = null
                existing.renewToken(cred.rtmToken, object : ResultCallback<Void> {
                    override fun onSuccess(responseInfo: Void?) { latch.countDown() }
                    override fun onFailure(errorInfo: ErrorInfo) {
                        renewErr = errorInfo.toString()
                        latch.countDown()
                    }
                })
                val completed = latch.await(10, TimeUnit.SECONDS)
                if (completed && renewErr == null) {
                    currentRtmToken = cred.rtmToken
                    return@withLock
                }
                Log.w(TAG, "RTM renewToken failed (completed=$completed err=$renewErr), re-logging in")
            }

            if (existing != null) {
                try {
                    val l = CountDownLatch(1)
                    existing.logout(object : ResultCallback<Void> {
                        override fun onSuccess(responseInfo: Void?) { l.countDown() }
                        override fun onFailure(errorInfo: ErrorInfo) { l.countDown() }
                    })
                    l.await(5, TimeUnit.SECONDS)
                } catch (_: Exception) {
                }
                currentRtmToken = null
                subscribedChannels.clear()
            }

            // When re-logging in for the same RTM user, reuse the existing RtmClient instance
            // instead of calling static RtmClient.release() while Agora RTC may be streaming
            // over the shared libaosl.so MPQ runtime.
            if (existing != null && action != RtmSessionAction.RECREATE_CLIENT) {
                val reloginErr = loginClient(existing, cred.rtmToken)
                if (reloginErr == null) {
                    currentRtmToken = cred.rtmToken
                    subscribeChannel(existing, cred.userId)
                    return@withLock
                }
                Log.w(TAG, "RTM in-place re-login failed ($reloginErr), recreating client")
            }

            val c =
                withContext(AgoraLifecycle.dispatcher) {
                    if (existing != null) {
                        try {
                            existing.release()
                        } catch (_: Exception) {
                        }
                    }
                    client = null
                    currentRtmUser = null
                    currentRtmToken = null
                    subscribedChannels.clear()

                    val config = RtmConfig.Builder(AGORA_APP_ID, cred.rtmUserId)
                        .eventListener(listener)
                        .build()
                    RtmClient.create(config)
                }

            val loginErr = loginClient(c, cred.rtmToken)
            if (loginErr != null) throw RuntimeException(loginErr)

            client = c
            currentRtmUser = cred.rtmUserId
            currentRtmToken = cred.rtmToken

            subscribeChannel(c, cred.userId)
        }

    private fun loginClient(c: RtmClient, token: String): String? {
        val loginLatch = CountDownLatch(1)
        var loginError: String? = null
        c.login(token, object : ResultCallback<Void> {
            override fun onSuccess(responseInfo: Void?) { loginLatch.countDown() }
            override fun onFailure(errorInfo: ErrorInfo) {
                loginError = errorInfo.toString()
                loginLatch.countDown()
            }
        })
        if (!loginLatch.await(15, TimeUnit.SECONDS)) return "RTM login timed out"
        return loginError?.let { "RTM login failed: $it" }
    }

    private suspend fun subscribeChannel(c: RtmClient, channel: String) {
        if (subscribedChannels.contains(channel)) return
        val latch = CountDownLatch(1)
        var err: String? = null
        val options = SubscribeOptions().apply { setWithMessage(true) }
        c.subscribe(channel, options, object : ResultCallback<Void> {
            override fun onSuccess(responseInfo: Void?) { latch.countDown() }
            override fun onFailure(errorInfo: ErrorInfo) { err = errorInfo.toString(); latch.countDown() }
        })
        latch.await(10, TimeUnit.SECONDS)
        if (err != null) {
            Log.w(TAG, "subscribe $channel failed: $err")
        } else {
            subscribedChannels.add(channel)
        }
    }

    fun release() {
        cachedCred = null
        AgoraLifecycle.post {
            val existing = client ?: return@post
            try {
                val latch = CountDownLatch(1)
                existing.logout(object : ResultCallback<Void> {
                    override fun onSuccess(responseInfo: Void?) { latch.countDown() }
                    override fun onFailure(errorInfo: ErrorInfo) { latch.countDown() }
                })
                latch.await(2, TimeUnit.SECONDS)
            } catch (_: Exception) {
            }
            try {
                existing.release()
            } catch (_: Exception) {
            }
            client = null
            currentRtmUser = null
            currentRtmToken = null
            subscribedChannels.clear()
        }
    }

    private fun md5Hex(file: File): String {
        val md = MessageDigest.getInstance("MD5")
        file.inputStream().use { input ->
            val buffer = ByteArray(1 shl 16)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                md.update(buffer, 0, n)
            }
        }
        val sb = StringBuilder()
        for (b in md.digest()) sb.append(String.format("%02x", b))
        return sb.toString()
    }

    private fun md5Base64(file: File): String {
        val md = MessageDigest.getInstance("MD5")
        file.inputStream().use { input ->
            val buffer = ByteArray(1 shl 16)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                md.update(buffer, 0, n)
            }
        }
        return Base64.encodeToString(md.digest(), Base64.NO_WRAP)
    }

    companion object {
        private val AGORA_APP_ID = BuildConfig.AGORA_APP_ID
        private const val TAG = "CloudPrint"
        private const val CRED_TTL_MS = 5 * 60_000L
        private const val ASK_TIMEOUT_MS = 6_000L

        internal enum class RtmSessionAction {
            /** Already logged in as this user with this exact token — skip renewToken/recreate. */
            REUSE,
            /** Already logged in as this user with an older token — call renewToken(newToken). */
            RENEW_TOKEN,
            /** Same user, existing RtmClient — logout + login in place without RtmClient.release(). */
            RELOGIN_SAME_CLIENT,
            /** Cold start or RTM user changed — release any old client and create a new RtmClient. */
            RECREATE_CLIENT,
        }

        internal fun decideRtmSessionAction(
            hasClient: Boolean,
            currentUser: String?,
            currentToken: String?,
            targetUser: String,
            targetToken: String,
            forceReconnect: Boolean,
        ): RtmSessionAction =
            when {
                !hasClient || currentUser != targetUser -> RtmSessionAction.RECREATE_CLIENT
                forceReconnect -> RtmSessionAction.RELOGIN_SAME_CLIENT
                currentToken == targetToken -> RtmSessionAction.REUSE
                else -> RtmSessionAction.RENEW_TOKEN
            }

        internal fun friendlyErrorCode(code: Int): String =
            when (code) {
                1009 -> AppStrings.get(R.string.cl_printer_busy_code, code)
                1010 -> AppStrings.get(R.string.cl_command_unavailable_state_code, code)
                else -> AppStrings.get(R.string.cl_printer_error_code, code)
            }

        /** What to do about a printer that isn't idle, from its `machine_status.status`. */
        internal fun busyMessage(machineStatus: Int?): String =
            when (machineStatus) {
                PrinterDownload.DOWNLOADING -> AppStrings.get(R.string.cl_printer_stuck_download)
                PrinterDownload.MAKING_VIDEO -> AppStrings.get(R.string.cl_printer_making_video)
                PrinterDownload.ASKING_TO_RESUME -> AppStrings.get(R.string.cl_printer_asks_to_resume)
                else -> friendlyErrorCode(1009)
            }

        internal fun friendlyRtmError(raw: String): String =
            if (isPrinterOfflineError(raw)) {
                AppStrings.get(R.string.cl_printer_offline)
            } else {
                raw
            }

        internal fun isRtmTransportError(msg: String): Boolean {
            if (isPrinterOfflineError(msg)) return false
            val m = msg.lowercase()
            return m.contains("timed out") ||
                m.contains("not connected") ||
                m.contains("not logged in") ||
                m.contains("token") ||
                m.contains("publish") ||
                m.contains("connection")
        }

        internal fun isPrinterOfflineError(message: String): Boolean {
            val m = message.lowercase()
            val friendly = AppStrings.get(R.string.cl_printer_offline)
            return m.contains("channel_receiver_offline") ||
                m.contains("user now is offline") ||
                m.contains("printer is offline") ||
                (friendly.isNotEmpty() && message.contains(friendly))
        }

        /**
         * True when the printer explicitly rejected a command due to its current state (e.g.
         * busy / invalid state) or is offline on RTM; resending the same command immediately
         * will only trigger the same rejection again.
         */
        internal fun isNonRetryablePrinterError(message: String): Boolean {
            val m = message.lowercase()
            return m.contains("code 1009") || m.contains("code 1010") ||
                message.contains(friendlyErrorCode(1009)) || message.contains(friendlyErrorCode(1010)) ||
                isPrinterOfflineError(message)
        }

        internal fun buildSlotMapJson(slots: List<PrintSlot>): org.json.JSONArray =
            org.json.JSONArray().apply {
                slots.forEach { put(JSONObject().put("t", it.t).put("canvas_id", it.canvasId).put("tray_id", it.trayId)) }
            }

        /**
         * CC2 `method: 1020` START_PRINT `config` payload (shared by Cloud RTM and LAN MQTT).
         * Per CC2_PROTOCOL.md: `printer_check` enables pre-print auto bed leveling (~200 s) and
         * `bedlevel_force` forces a fresh probe even if a cached bed mesh exists.
         */
        internal fun buildCc2StartPrintConfig(
            slots: List<PrintSlot>,
            bedLeveling: Boolean,
            timelapse: Boolean = false,
        ): JSONObject =
            JSONObject()
                .put("delay_video", timelapse)
                .put("printer_check", bedLeveling)
                .put("print_layout", "A")
                .put("bedlevel_force", bedLeveling)
                .put("slot_map", buildSlotMapJson(slots))
    }
}