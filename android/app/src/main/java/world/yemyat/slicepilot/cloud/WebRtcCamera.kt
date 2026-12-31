package world.yemyat.slicepilot.cloud

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebView
import androidx.annotation.Keep
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import world.yemyat.slicepilot.cloud.CameraStream.StreamFailureReason
import world.yemyat.slicepilot.cloud.CameraStream.StreamOutcome
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.URI
import java.util.concurrent.TimeUnit

/**
 * Cameras that only speak WebRTC: the SPARKX i7 and the K2 family have no MJPEG stream on 8080,
 * they answer one offer posted to `http://<ip>:8000/call/webrtc_local`.
 *
 * The phone's own web view does the WebRTC part, so the app needs no media library of its own.
 * The offer is posted from here rather than from the page: the printer sends no CORS headers, and
 * the web view hides the phone's address behind an mDNS name the printer cannot look up.
 */
class WebRtcCamera(private val context: Context) {
    private var web: WebView? = null

    private sealed interface PageEvent {
        data class Offer(val sdp: String) : PageEvent

        data object Playing : PageEvent

        data class Failed(val message: String) : PageEvent
    }

    @Keep
    private class Bridge(private val events: Channel<PageEvent>) {
        @JavascriptInterface
        fun post(
            type: String,
            text: String,
        ) {
            when (type) {
                "offer" -> events.trySend(PageEvent.Offer(text))
                "playing" -> events.trySend(PageEvent.Playing)
                "failed" -> events.trySend(PageEvent.Failed(text))
            }
        }
    }

    /**
     * Shows the camera behind [url] until it drops, fails or the coroutine is cancelled.
     * [onView] gets the view to put on screen, [onPlaying] follows with the first picture.
     */
    suspend fun play(
        url: String,
        onView: (View) -> Unit,
        onPlaying: () -> Unit,
    ): StreamOutcome =
        withContext(Dispatchers.Main) {
            val startedAt = System.currentTimeMillis()
            var firstFrameMs: Long? = null

            fun outcome(
                reason: StreamFailureReason,
                message: String? = null,
                httpCode: Int? = null,
            ) = StreamOutcome(
                url = url,
                httpCode = httpCode,
                framesDecoded = if (firstFrameMs != null) 1 else 0,
                durationMs = System.currentTimeMillis() - startedAt,
                firstFrameMs = firstFrameMs,
                reason = reason,
                errorMessage = message,
            )

            // Most printers tried here have nothing on this port: find out before starting a web view.
            when (val probe = withContext(Dispatchers.IO) { probePort(url) }) {
                null -> Unit
                else -> return@withContext outcome(probe)
            }

            val events = Channel<PageEvent>(Channel.UNLIMITED)
            try {
                val view = createWebView(events)
                web = view
                onView(view)
                view.loadDataWithBaseURL("https://camera.slicepilot.invalid/", PAGE, "text/html", "utf-8", null)

                val offer =
                    when (val e = withTimeoutOrNull(OFFER_TIMEOUT_MS) { events.receive() }) {
                        is PageEvent.Offer -> e.sdp
                        is PageEvent.Failed -> return@withContext outcome(StreamFailureReason.IO_ERROR, e.message)
                        else -> return@withContext outcome(StreamFailureReason.IO_ERROR, "no offer from the web view")
                    }
                val reply = withContext(Dispatchers.IO) { exchange(url, offer) }
                val answer =
                    reply.sdp ?: return@withContext outcome(reply.reason, reply.message, reply.httpCode)
                view.evaluateJavascript("answer(${JSONObject.quote(answer)})", null)

                val first =
                    try {
                        withTimeout(FIRST_FRAME_TIMEOUT_MS) { events.receive() }
                    } catch (_: TimeoutCancellationException) {
                        return@withContext outcome(StreamFailureReason.READ_TIMEOUT, "no video after the answer")
                    }
                if (first is PageEvent.Failed) {
                    return@withContext outcome(StreamFailureReason.IO_ERROR, first.message)
                }
                firstFrameMs = System.currentTimeMillis() - startedAt
                onPlaying()
                var last = events.receive()
                while (last !is PageEvent.Failed) last = events.receive()
                outcome(StreamFailureReason.STREAM_DROPPED, last.message)
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                // No usable web view on this phone (removed, disabled or being updated).
                outcome(StreamFailureReason.IO_ERROR, e.message)
            } finally {
                release()
                events.close()
            }
        }

    /** The picture on screen right now, or null when there is none. */
    suspend fun capture(): Bitmap? {
        val view = web ?: return null
        val shot = CompletableDeferred<String>()
        withContext(Dispatchers.Main) { view.evaluateJavascript("capture()") { shot.complete(it.orEmpty()) } }
        val dataUrl = withTimeoutOrNull(4_000) { shot.await() } ?: return null
        return withContext(Dispatchers.Default) {
            val encoded = dataUrl.trim('"').substringAfter("base64,", "").replace("\\/", "/")
            if (encoded.isEmpty()) return@withContext null
            runCatching {
                val bytes = Base64.decode(encoded, Base64.DEFAULT)
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            }.getOrNull()
        }
    }

    private fun release() {
        val view = web ?: return
        web = null
        // The printer serves one viewer at a time, so hang up instead of leaving it to time out.
        view.evaluateJavascript("hangUp()", null)
        Handler(Looper.getMainLooper()).postDelayed({
            (view.parent as? ViewGroup)?.removeView(view)
            view.removeJavascriptInterface(BRIDGE)
            view.destroy()
        }, 250)
    }

    @SuppressLint("SetJavaScriptEnabled", "ClickableViewAccessibility")
    private fun createWebView(events: Channel<PageEvent>): WebView =
        object : WebView(context) {
            // Pinch and double tap belong to the camera screen around it.
            override fun dispatchTouchEvent(event: MotionEvent?): Boolean = false
        }.apply {
            // Left at the default "wrap content", the web view gives the page a height of zero.
            layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            setBackgroundColor(Color.BLACK)
            isFocusable = false
            isVerticalScrollBarEnabled = false
            isHorizontalScrollBarEnabled = false
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            settings.javaScriptEnabled = true
            settings.mediaPlaybackRequiresUserGesture = false
            settings.allowFileAccess = false
            settings.allowContentAccess = false
            webChromeClient =
                object : WebChromeClient() {
                    // Without this the web view draws a grey play button until the first picture.
                    override fun getDefaultVideoPoster(): Bitmap = Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888)
                }
            addJavascriptInterface(Bridge(events), BRIDGE)
        }

    internal data class Reply(
        val sdp: String? = null,
        val reason: StreamFailureReason = StreamFailureReason.IO_ERROR,
        val httpCode: Int? = null,
        val message: String? = null,
    )

    companion object {
        private const val BRIDGE = "SlicePilot"
        private const val DEFAULT_PORT = 8000
        private const val OFFER_TIMEOUT_MS = 10_000L
        private const val FIRST_FRAME_TIMEOUT_MS = 15_000L

        fun url(host: String): String = "webrtc://$host:$DEFAULT_PORT/call/webrtc_local"

        fun isWebRtcUrl(url: String): Boolean = url.startsWith("webrtc://", ignoreCase = true)

        internal fun httpUrl(url: String): String = "http://" + url.substringAfter("://")

        /** Null when something listens there, else why not. */
        private fun probePort(url: String): StreamFailureReason? =
            try {
                val u = URI(httpUrl(url))
                java.net.Socket().use {
                    it.connect(java.net.InetSocketAddress(u.host, if (u.port > 0) u.port else DEFAULT_PORT), 3_000)
                }
                null
            } catch (e: Exception) {
                failureReason(e)
            }

        private fun failureReason(e: Exception): StreamFailureReason =
            when (e) {
                is java.net.SocketTimeoutException -> StreamFailureReason.CONNECT_TIMEOUT
                is java.net.ConnectException -> StreamFailureReason.CONNECTION_REFUSED
                is java.net.NoRouteToHostException, is java.net.UnknownHostException -> StreamFailureReason.HOST_UNREACHABLE
                else -> StreamFailureReason.IO_ERROR
            }

        /** The phone's address on the network the printer is on. */
        private fun localAddressToward(host: String): String? =
            try {
                DatagramSocket().use {
                    it.connect(InetAddress.getByName(host), DEFAULT_PORT)
                    it.localAddress?.hostAddress?.takeIf { a -> isUsableIpv4(a) }
                }
            } catch (_: Exception) {
                null
            }

        private val IPV4 = Regex("""\d{1,3}(\.\d{1,3}){3}""")
        private val LOW_H264 = Regex("^a=rtpmap:(\\d|[1-8]\\d|9[0-5]) H264/", RegexOption.IGNORE_CASE)
        private val RESEND = Regex("^a=fmtp:(\\d+) apt=(\\d+)\\s*$")
        private val FORMAT_LINE = Regex("^a=(?:rtpmap|fmtp|rtcp-fb):(\\d+) ")

        private fun isUsableIpv4(address: String): Boolean =
            IPV4.matches(address) && address != "0.0.0.0" && !address.startsWith("169.254.") && !address.startsWith("127.")

        /**
         * Puts [localIp] where the web view wrote an address the printer cannot reach (an
         * `xxxx.local` name above all), and keeps CRLF: the K1C's camera service dies on bare LF.
         * H.264 formats numbered below 96 are left out: the SPARKX i7's service cannot handle them.
         */
        internal fun rewriteOffer(
            sdp: String,
            localIp: String?,
        ): String {
            val lines = sdp.replace("\r\n", "\n").trimEnd('\n').split("\n")
            val low = lines.mapNotNull { LOW_H264.find(it)?.groupValues?.get(1) }.toMutableSet()
            low += lines.mapNotNull { line -> RESEND.find(line)?.takeIf { it.groupValues[2] in low }?.groupValues?.get(1) }
            return lines
                .filterNot { line -> FORMAT_LINE.find(line)?.let { it.groupValues[1] in low } == true }
                .joinToString("\r\n", postfix = "\r\n") { line ->
                    val fields = line.split(" ")
                    when {
                        line.startsWith("m=") -> fields.filterIndexed { i, field -> i < 3 || field !in low }.joinToString(" ")
                        localIp == null || !line.startsWith("a=candidate:") || fields.size < 6 || isUsableIpv4(fields[4]) -> line
                        else -> fields.toMutableList().also { it[4] = localIp }.joinToString(" ")
                    }
                }
        }

        internal fun encodeOffer(sdp: String): String =
            java.util.Base64.getEncoder().encodeToString(
                JSONObject().put("type", "offer").put("sdp", sdp).toString().toByteArray(),
            )

        /** The SDP in the printer's reply: base64 around `{"type":"answer","sdp":...}`. */
        internal fun decodeAnswer(body: String): String? {
            val text = body.trim().trim('"')
            val json =
                if (text.startsWith("{")) {
                    text
                } else {
                    try {
                        String(java.util.Base64.getMimeDecoder().decode(text))
                    } catch (_: IllegalArgumentException) {
                        return null
                    }
                }
            return try {
                JSONObject(json).optString("sdp", "").takeIf { it.startsWith("v=") }
            } catch (_: org.json.JSONException) {
                null
            }
        }

        internal fun exchange(
            url: String,
            offer: String,
        ): Reply {
            val target = httpUrl(url)
            return try {
                val body = encodeOffer(rewriteOffer(offer, localAddressToward(URI(target).host)))
                val client =
                    SharedHttpClient.base
                        .newBuilder()
                        .connectTimeout(5, TimeUnit.SECONDS)
                        .readTimeout(10, TimeUnit.SECONDS)
                        .build()
                // Creality's own page sends exactly this content type.
                val request = Request.Builder().url(target).post(body.toByteArray().toRequestBody("plain/text".toMediaType())).build()
                client.newCall(request).execute().use { response ->
                    if (!response.isSuccessful) {
                        return Reply(reason = StreamFailureReason.HTTP_ERROR, httpCode = response.code)
                    }
                    val answer = decodeAnswer(response.body?.string().orEmpty())
                    if (answer != null) Reply(sdp = answer) else Reply(reason = StreamFailureReason.EOF_NO_FRAMES, message = "no answer in the reply")
                }
            } catch (e: Exception) {
                val reason = failureReason(e)
                Reply(
                    // The port answered a moment ago, so a timeout here is the camera not replying.
                    reason = if (reason == StreamFailureReason.CONNECT_TIMEOUT) StreamFailureReason.READ_TIMEOUT else reason,
                    message = e.message,
                )
            }
        }

        /** Kept the same as `WebRtcCamera.swift`. */
        private val PAGE =
            """
            <!doctype html><html><head><meta charset="utf-8">
            <meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
            <style>
            html,body{margin:0;height:100%;background:#000;overflow:hidden}
            video{width:100%;height:100%;object-fit:contain;opacity:0;pointer-events:none}
            </style></head><body><video id="v" aria-hidden="true" autoplay muted playsinline></video><script>
            var v=document.getElementById('v'),pc=null,shown=false,over=false,bytes=-1,quiet=0,lost=0,frames=0,drawn=false,stuck=0,tries=0;
            function send(t,p){
              if(window.SlicePilot)SlicePilot.post(t,p||'');
              else webkit.messageHandlers.SlicePilot.postMessage({type:t,text:p||''});
            }
            function fail(m){if(over)return;over=true;send('failed',String(m));}
            function play(){var p=v.play();if(p&&p.catch)p.catch(function(){});}
            function picture(){
              if(shown||over||!v.videoWidth)return;
              shown=true;v.style.opacity=1;send('playing');
            }
            // Moved to another window (full screen), the iPhone's web view can stop drawing while the video goes on.
            function redraw(more){
              var n=v.getVideoPlaybackQuality().totalVideoFrames,s=v.srcObject;
              if(n>frames){tries=0;if(frames>0)drawn=true;}
              stuck=drawn&&more&&n===frames&&!document.hidden?stuck+1:0;frames=n;
              if(stuck>=2){
                stuck=0;if(++tries>4)return fail('picture stopped');
                v.srcObject=null;v.srcObject=s;play();
              }
            }
            function watch(){
              if(over||!pc)return;
              picture();
              pc.getStats().then(function(all){
                var now=0;
                all.forEach(function(r){if(r.type==='inbound-rtp')now+=r.bytesReceived||0;});
                if(shown)redraw(now>bytes);
                quiet=now>bytes?0:quiet+1;bytes=now;
                if(shown&&quiet>=8)fail('video stopped');
              }).catch(function(){});
              var s=pc.iceConnectionState;
              lost=s==='disconnected'?lost+1:0;
              if(s==='failed'||s==='closed'||lost>=5)fail('connection '+s);
            }
            async function start(){
              try{
                pc=new RTCPeerConnection({iceServers:[]});
                pc.ontrack=function(e){v.srcObject=(e.streams&&e.streams[0])||new MediaStream([e.track]);play();};
                pc.addTransceiver('video',{direction:'sendrecv'});
                await pc.setLocalDescription(await pc.createOffer());
                await new Promise(function(done){
                  if(pc.iceGatheringState==='complete')return done();
                  pc.addEventListener('icegatheringstatechange',function(){if(pc.iceGatheringState==='complete')done();});
                  setTimeout(done,3000);
                });
                send('offer',pc.localDescription.sdp);
              }catch(e){fail(e);}
            }
            function answer(sdp){
              pc.setRemoteDescription({type:'answer',sdp:sdp}).then(function(){setInterval(watch,1000);},fail);
            }
            function capture(){
              if(!v.videoWidth)return '';
              var c=document.createElement('canvas');c.width=v.videoWidth;c.height=v.videoHeight;
              c.getContext('2d').drawImage(v,0,0);
              return c.toDataURL('image/jpeg',0.92);
            }
            function hangUp(){over=true;if(pc)pc.close();v.srcObject=null;}
            v.addEventListener('loadeddata',picture);v.addEventListener('playing',picture);v.addEventListener('resize',picture);
            document.addEventListener('visibilitychange',function(){if(!document.hidden)play();});
            start();
            </script></body></html>
            """.trimIndent()
    }
}
