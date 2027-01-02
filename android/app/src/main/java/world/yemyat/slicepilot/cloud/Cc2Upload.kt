package world.yemyat.slicepilot.cloud

import android.util.Log
import kotlinx.coroutines.delay
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.ConnectionPool
import okhttp3.Headers
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import org.json.JSONObject
import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * Sends a G-code file to a Centauri Carbon 2 (`PUT /upload`), in pieces and by the rules of the printer:
 *
 * - An upload belongs to its TCP connection. A piece sent again or over a new connection makes the printer drop
 *   the file. It says so with HTTP 200 and an `error_code`, and then rejects the start (1021).
 * - After 5 to 10 seconds without a whole piece it drops the upload, too (HTTP 408). Over a slow connection
 *   pieces of 1 MiB never get there in time.
 * - It takes no more than three unfinished uploads (HTTP 429) and forgets one after 5 to 10 seconds.
 * - It only takes files while it does nothing else (HTTP 400).
 */
internal object Cc2Upload {
    /** [message] is for the user, [reason] for the error report. */
    class Problem(
        val message: String,
        val reason: String,
        internal val startOver: Boolean,
    )

    private const val TAG = "LanPrint"
    private const val FIRST_PIECE = 256 * 1024
    private const val SMALLEST_PIECE = 64 * 1024
    private const val LARGEST_PIECE = 1024 * 1024
    private val PAUSES_MS = longArrayOf(0, 500, 10_000)
    private val OCTET_STREAM = "application/octet-stream".toMediaType()

    private val http by lazy {
        SharedHttpClient.base
            .newBuilder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .writeTimeout(60, TimeUnit.SECONDS)
            // The last piece is answered only after the printer has checked the whole file.
            .readTimeout(180, TimeUnit.SECONDS)
            .retryOnConnectionFailure(false)
            .build()
    }

    /** Returns null when the printer has the file, otherwise what went wrong. */
    suspend fun send(
        ip: String,
        file: File,
        token: String,
        port: Int = 80,
        pausesMs: LongArray = PAUSES_MS,
        onStatus: (String) -> Unit,
    ): Problem? {
        val headers =
            Headers
                .Builder()
                .add("X-File-Name", fileNameHeader(file.name))
                .add("X-File-MD5", LanPrintManager.md5Hex(file))
                .addUnsafeNonAscii("X-Token", token)
                .build()
        var problem: Problem? = null
        for (pause in pausesMs) {
            delay(pause)
            problem =
                try {
                    sendOnce(ip, "http://$ip:$port/upload", file, headers, onStatus)
                } catch (e: IOException) {
                    Problem(AppStrings.get(R.string.lan_err_upload_failed), "$e", startOver = false)
                } ?: return null
            Log.w(TAG, "CC2 upload: ${problem.reason}")
            if (!problem.startOver) break
        }
        return problem
    }

    private suspend fun sendOnce(
        ip: String,
        url: String,
        file: File,
        headers: Headers,
        onStatus: (String) -> Unit,
    ): Problem? {
        val total = file.length()
        val client = http.newBuilder().connectionPool(ConnectionPool(1, 5, TimeUnit.MINUTES)).build()
        try {
            RandomAccessFile(file, "r").use { input ->
                var offset = 0L
                var size = FIRST_PIECE
                while (offset < total) {
                    val piece = ByteArray(minOf(size.toLong(), total - offset).toInt())
                    input.readFully(piece)
                    val request =
                        Request
                            .Builder()
                            .url(url)
                            .headers(headers)
                            .header("Content-Range", "bytes $offset-${offset + piece.size - 1}/$total")
                            .put(piece.toRequestBody(OCTET_STREAM))
                            .build()
                    val began = System.nanoTime()
                    val (code, body) =
                        try {
                            client.newCall(request).answer()
                        } catch (e: IOException) {
                            return Problem(LanPrintManager.brokenUploadMessage(ip, e), "$e", startOver = true)
                        }
                    problemIn(code, body)?.let { return it }
                    size = pieceSize(piece.size, (System.nanoTime() - began) / 1e9)
                    offset += piece.size
                    onStatus(AppStrings.get(R.string.lan_status_uploading_percent, (offset * 100 / total).toInt()))
                }
            }
            return null
        } finally {
            client.connectionPool.evictAll()
        }
    }

    private fun problemIn(
        code: Int,
        body: String,
    ): Problem? {
        val error =
            try {
                JSONObject(body).optInt("error_code", 0)
            } catch (_: Exception) {
                0
            }
        if (code in 200..299 && error == 0) return null
        val reason = "HTTP $code ${body.take(160)}"
        return when (code) {
            400 -> Problem(AppStrings.get(R.string.lan_err_printer_busy), reason, startOver = false)
            401 -> Problem(LanPrintManager.ACCESS_CODE_REJECTED_MESSAGE, reason, startOver = false)
            408 -> Problem(AppStrings.get(R.string.lan_err_wifi_too_slow), reason, startOver = true)
            else ->
                Problem(
                    AppStrings.get(R.string.lan_err_upload_http_code, code, body.take(200)),
                    reason,
                    startOver = code == 429 || code !in 400..499,
                )
        }
    }

    /** The size of the next piece, for about a second of sending. */
    internal fun pieceSize(
        sent: Int,
        seconds: Double,
    ): Int = (sent / seconds.coerceAtLeast(0.01)).toInt().coerceIn(SMALLEST_PIECE, LARGEST_PIECE)

    /** The printer decodes `%XX` in this header, as Elegoo's web client sends it. */
    internal fun fileNameHeader(name: String): String =
        buildString {
            for (byte in name.toByteArray(Charsets.UTF_8)) {
                val c = byte.toInt() and 0xFF
                // A space at the start of a header is dropped.
                val plain = c in 0x21..0x7E && c != '%'.code || c == ' '.code && isNotEmpty()
                if (plain) append(c.toChar()) else append('%').append("0123456789ABCDEF"[c shr 4]).append("0123456789ABCDEF"[c and 15])
            }
        }

    private suspend fun Call.answer(): Pair<Int, String> =
        suspendCancellableCoroutine { waiting ->
            waiting.invokeOnCancellation { cancel() }
            enqueue(
                object : Callback {
                    override fun onFailure(
                        call: Call,
                        e: IOException,
                    ) {
                        if (waiting.isActive) waiting.resumeWithException(e)
                    }

                    override fun onResponse(
                        call: Call,
                        response: Response,
                    ) {
                        try {
                            val answer = response.use { it.code to it.body?.string().orEmpty() }
                            if (waiting.isActive) waiting.resume(answer)
                        } catch (e: IOException) {
                            if (waiting.isActive) waiting.resumeWithException(e)
                        }
                    }
                },
            )
        }
}
