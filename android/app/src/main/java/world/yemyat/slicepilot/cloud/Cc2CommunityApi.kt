package world.yemyat.slicepilot.cloud

import android.util.Log
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.io.IOException
import java.util.concurrent.TimeUnit

/**
 * The web service that the community firmware for the Centauri Carbon 2
 * (github.com/Neme77/centauri-carbon-2-community) runs next to Elegoo's own MQTT service.
 * Elegoo's firmware has no command to skip an object and nothing listening on this port.
 *
 * All calls block, so make them on an IO thread.
 */
class Cc2CommunityApi(
    private val port: Int = DEFAULT_PORT,
) {
    data class Objects(
        val objects: List<PrintObject>,
        val excluded: Set<String>,
        val current: String?,
    )

    /** [BUSY]: the printer runs one command at a time, and a filament change holds the next one up for a minute or two. */
    enum class SkipReply { ACCEPTED, BUSY, REFUSED, NO_ANSWER }

    /** Whether the printer can skip objects with this firmware; null when nothing answered. */
    fun canSkipObjects(ip: String): Boolean? =
        call(ip, "/api/v1/system/info") { code, body ->
            code == 200 && parseCanSkipObjects(body)
        }

    /** The objects of the running print; null while the printer can't tell (it answers 503 as a print starts). */
    fun objects(ip: String): Objects? =
        call(ip, "/api/exclude-objects") { code, body ->
            if (code == 200) parseObjects(body) else null
        }

    /** Asks the printer to skip [name]. "Accepted" only means that the command is on its way. */
    fun skipObject(
        ip: String,
        name: String,
    ): SkipReply =
        call(
            ip,
            "/api/control",
            { header("X-CC2-Request", "1").post("object:exclude:$name".toByteArray(Charsets.UTF_8).toRequestBody()) },
        ) { code, body ->
            Log.i(TAG, "skip object answered HTTP $code")
            when {
                code in 200..299 -> SkipReply.ACCEPTED
                code == 409 && BUSY_REPLY in body -> SkipReply.BUSY
                else -> SkipReply.REFUSED
            }
        } ?: SkipReply.NO_ANSWER

    private fun <T> call(
        ip: String,
        path: String,
        prepare: Request.Builder.() -> Request.Builder = { this },
        read: (code: Int, body: String) -> T?,
    ): T? =
        try {
            val request = Request.Builder().url("http://$ip:$port$path").prepare().build()
            http.newCall(request).execute().use { read(it.code, it.peekBody(MAX_REPLY_BYTES).string()) }
        } catch (e: IOException) {
            Log.d(TAG, "no answer: ${e.message}")
            null
        } catch (e: IllegalArgumentException) {
            // An address that isn't valid in a web address.
            Log.d(TAG, "bad address: ${e.message}")
            null
        }

    companion object {
        private const val TAG = "Cc2Community"
        const val DEFAULT_PORT = 8081
        private const val BUSY_REPLY = "Another command is running"
        private const val MAX_REPLY_BYTES = 1024L * 1024L

        private val http: OkHttpClient by lazy {
            SharedHttpClient.base
                .newBuilder()
                .connectTimeout(3, TimeUnit.SECONDS)
                .callTimeout(8, TimeUnit.SECONDS)
                .followRedirects(false)
                // A repeated command could reach the printer twice.
                .retryOnConnectionFailure(false)
                .build()
        }

        internal fun parseCanSkipObjects(body: String): Boolean {
            val json = runCatching { JSONObject(body) }.getOrNull() ?: return false
            return json.optString("platform") == "cc2-community" &&
                // Changes that break this version get another address and number.
                json.optInt("api_version") == 1 &&
                json.optJSONObject("capabilities")?.optBoolean("object_exclusion") == true
        }

        internal fun parseObjects(body: String): Objects? {
            val json = runCatching { JSONObject(body) }.getOrNull() ?: return null
            val result = json.optJSONObject("result") ?: json
            val status = result.optJSONObject("status") ?: result
            val state = status.optJSONObject("exclude_object") ?: return null
            val (objects, excluded, current) =
                LanPrintMonitorMoonraker.parseExcludeObject(state, emptyList(), emptySet(), null)
            // The command only carries the name, so two objects with one name can't be told apart.
            val unique = objects.groupBy { it.name }.values.mapNotNull { it.singleOrNull() }
            return Objects(unique, excluded, current)
        }
    }
}
