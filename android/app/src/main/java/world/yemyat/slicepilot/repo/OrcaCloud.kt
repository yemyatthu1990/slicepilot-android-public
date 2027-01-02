package world.yemyat.slicepilot.repo

import android.content.SharedPreferences
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONException
import org.json.JSONObject
import world.yemyat.slicepilot.cloud.auth.SecureTokenStore
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.net.URLDecoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64

/**
 * The user's own profiles from Orca Cloud, where OrcaSlicer 2.4 and later keeps them. Uses the sign-in of
 * OrcaSlicer itself (`OrcaCloudServiceAgent.cpp`): Orca's login page in a web view, which talks to the app through
 * `window.wx`, and for Google, Apple and GitHub the browser, which ends on our own `localhost` page.
 *
 * That sign-in could also change and delete profiles. This only ever reads them.
 */
class OrcaCloud(
    private val prefs: SharedPreferences,
    private val userAgent: String,
    private val authUrl: String = AUTH_URL,
    private val apiUrl: String = API_URL,
    private val now: () -> Long = System::currentTimeMillis,
) {
    data class Session(
        val accessToken: String,
        val refreshToken: String,
        val name: String,
    )

    /** One profile as Orca Cloud keeps it: [json] is what OrcaSlicer would have saved as a preset file. */
    data class Profile(
        val name: String,
        val json: String,
    )

    /** The sign-in is over: taken back, or not used for too long. */
    class SignedOutException : IOException()

    class HttpException(
        val code: Int,
    ) : IOException("HTTP $code")

    /** One attempt to sign in. The answer has to carry its [state], and only its [verifier] makes the code worth anything. */
    class Attempt {
        val verifier: String = randomText(32)
        val state: String = randomText(16)

        /** What the login page asks for with `get_login_cmd`. */
        fun loginConfig(port: Int): String =
            JSONObject()
                .put("action", "login_config")
                .put("backend_url", AUTH_URL)
                .put("apikey", PUBLIC_KEY)
                .put(
                    "pkce",
                    JSONObject()
                        .put("code_challenge", challenge(verifier))
                        .put("code_challenge_method", "S256")
                        .put("state", state)
                        .put("redirect_uri", "http://localhost:$port/callback")
                        .put("loopback_port", port),
                ).toString()

        /** Reads the browser's request to our `localhost` page; null when it is not the answer. */
        fun parseCallback(target: String): BambuSocialLogin.CallbackResult? {
            if (target.substringBefore('?') != "/callback") return null
            val params =
                target.substringAfter('?', "").split('&').filter { '=' in it }.associate {
                    it.substringBefore('=') to
                        runCatching { URLDecoder.decode(it.substringAfter('='), "UTF-8") }.getOrDefault("")
                }
            (params["error_description"] ?: params["error"])?.takeIf { it.isNotBlank() }?.let {
                return BambuSocialLogin.CallbackResult.Error(it)
            }
            if ((params["orca_state"] ?: params["state"]) != state) return null
            return params["code"]?.takeIf { it.isNotBlank() }?.let { BambuSocialLogin.CallbackResult.Ticket(it) }
        }

        /** The session in the page's `user_login` message, after a sign-in with email and password. */
        fun parseLogin(data: JSONObject): Session? {
            if (data.optString("state") != state) return null
            val access = data.optString("token")
            val refresh = data.optString("refresh_token")
            if (access.isBlank() || refresh.isBlank()) return null
            return Session(access, refresh, firstText(data, "nickname", "name", "username"))
        }
    }

    private val lock = Mutex()

    val session: Session?
        get() {
            val json = SecureTokenStore.getString(prefs, KEY)?.let(::objectOrNull) ?: return null
            return Session(json.optString("access"), json.optString("refresh"), json.optString("name"))
                .takeIf { it.refreshToken.isNotBlank() }
        }

    fun save(session: Session?) {
        val json =
            session?.let {
                JSONObject().put("access", it.accessToken).put("refresh", it.refreshToken).put("name", it.name).toString()
            }
        SecureTokenStore.putString(prefs, KEY, json)
    }

    /** Trades the code from the browser for a session, and keeps it. */
    suspend fun signIn(
        code: String,
        attempt: Attempt,
    ) {
        val body = JSONObject().put("auth_code", code).put("code_verifier", attempt.verifier)
        var tries = 0
        while (true) {
            try {
                save(parseTokens(request("POST", "$authUrl/auth/v1/token?grant_type=pkce", body = body), fallbackName = ""))
                return
            } catch (e: IOException) {
                // Right after the browser closes, Android can still hold back the app's network.
                if (!BambuSocialLogin.isRetryableNetworkError(e) || ++tries > 4) throw e
                delay(500L * tries)
            }
        }
    }

    /** Forgets the sign-in here, and tells Orca Cloud when it can be reached. Other devices stay signed in. */
    suspend fun signOut() {
        withContext(Dispatchers.IO) {
            lock.withLock {
                val old = session ?: return@withLock
                save(null)
                runCatching { request("POST", "$authUrl/auth/v1/logout?scope=local", token = old.accessToken, body = JSONObject()) }
            }
        }
    }

    /** Every profile of the account. */
    suspend fun profiles(): List<Profile> =
        withContext(Dispatchers.IO) {
            lock.withLock {
                var current = session ?: throw SignedOutException()
                if (expiresSoon(current.accessToken)) current = refreshed(current)
                val url = "$apiUrl/api/v1/sync/pull"
                val answer =
                    try {
                        request("GET", url, token = current.accessToken)
                    } catch (e: HttpException) {
                        if (e.code != 401) throw e
                        request("GET", url, token = refreshed(current).accessToken)
                    }
                parseProfiles(answer)
            }
        }

    /** A refresh token works once, so the new pair is saved before anything else happens. */
    private suspend fun refreshed(old: Session): Session {
        val answer =
            try {
                request(
                    "POST",
                    "$authUrl/auth/v1/token?grant_type=refresh_token",
                    body = JSONObject().put("refresh_token", old.refreshToken),
                )
            } catch (e: HttpException) {
                if (e.code !in listOf(400, 401, 403)) throw e
                save(null)
                throw SignedOutException()
            }
        return parseTokens(answer, fallbackName = old.name).also(::save)
    }

    private fun expiresSoon(token: String): Boolean {
        val expires =
            runCatching {
                JSONObject(String(Base64.getUrlDecoder().decode(token.split('.')[1]))).getLong("exp") * 1000
            }.getOrNull() ?: return false
        return now() > expires - 60_000
    }

    private suspend fun request(
        method: String,
        url: String,
        token: String? = null,
        body: JSONObject? = null,
    ): String =
        withContext(Dispatchers.IO) {
            val conn = URL(url).openConnection() as HttpURLConnection
            try {
                conn.requestMethod = method
                conn.connectTimeout = 15_000
                conn.readTimeout = 30_000
                conn.instanceFollowRedirects = false
                conn.setRequestProperty("User-Agent", userAgent)
                conn.setRequestProperty("Accept", "application/json")
                conn.setRequestProperty("apikey", PUBLIC_KEY)
                if (token != null) conn.setRequestProperty("Authorization", "Bearer $token")
                if (body != null) {
                    conn.doOutput = true
                    conn.setRequestProperty("Content-Type", "application/json")
                    conn.outputStream.use { it.write(body.toString().toByteArray()) }
                }
                if (conn.responseCode !in 200..299) throw HttpException(conn.responseCode)
                conn.inputStream.bufferedReader().use { it.readText() }
            } finally {
                conn.disconnect()
            }
        }

    companion object {
        const val LOGIN_URL = "https://cloud.orcaslicer.com/orcaslicer-login"
        private const val AUTH_URL = "https://auth.orcaslicer.com"
        private const val API_URL = "https://api.orcaslicer.com"

        /** Names the project at the login server; the same in every copy of OrcaSlicer, and no secret. */
        private const val PUBLIC_KEY = "sb_publishable_lvVe_whOi80SU9BPSxM1kA_tbt9AbR_"

        private const val KEY = "orca_cloud_session"

        /** Where a printer is and how to get into it. Nothing for slicing, so it stays out of the app. */
        private val CONNECTION_KEYS = listOf("print_host", "printhost_")

        /** True for an address on Orca's login page, the only page that may talk to the app. */
        fun isLoginPage(url: String?): Boolean = originOf(url) == originOf(LOGIN_URL)

        /** True for the address that starts a sign-in with Google, Apple or GitHub. */
        fun isBrowserSignIn(url: String?): Boolean =
            originOf(url) == AUTH_URL && runCatching { URI(url).path }.getOrNull() == "/auth/v1/authorize"

        private fun originOf(url: String?): String? =
            runCatching { URI(url.orEmpty()) }.getOrNull()?.let { "${it.scheme}://${it.rawAuthority}" }

        fun parseProfiles(answer: String): List<Profile> {
            val rows = (objectOrNull(answer) ?: throw IOException("no profile list")).optJSONArray("upserts") ?: return emptyList()
            return (0 until rows.length()).mapNotNull { index ->
                val row = rows.optJSONObject(index) ?: return@mapNotNull null
                val content = row.optJSONObject("content") ?: return@mapNotNull null
                val name = content.optString("name").ifBlank { row.optString("name") }
                if (name.isBlank()) return@mapNotNull null
                content.put("name", name)
                content.keys().asSequence().toList()
                    .filter { key -> CONNECTION_KEYS.any(key::startsWith) }
                    .forEach(content::remove)
                Profile(name, content.toString())
            }
        }

        private fun parseTokens(
            answer: String,
            fallbackName: String,
        ): Session {
            val json = objectOrNull(answer) ?: throw IOException("no session")
            val access = json.optString("access_token")
            val refresh = json.optString("refresh_token")
            if (access.isBlank() || refresh.isBlank()) throw IOException("no session")
            val about = json.optJSONObject("user")?.optJSONObject("user_metadata") ?: JSONObject()
            val name = firstText(about, "display_name", "nickname", "full_name", "name", "username")
            return Session(access, refresh, name.ifBlank { fallbackName })
        }

        private fun firstText(
            json: JSONObject,
            vararg keys: String,
        ): String = keys.firstNotNullOfOrNull { key -> json.optString(key).takeIf { it.isNotBlank() && it != "null" } }.orEmpty()

        private fun objectOrNull(text: String): JSONObject? =
            try {
                JSONObject(text)
            } catch (_: JSONException) {
                null
            }

        private fun randomText(bytes: Int): String = encode(ByteArray(bytes).also { SecureRandom().nextBytes(it) })

        internal fun challenge(verifier: String): String =
            encode(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray()))

        private fun encode(bytes: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    }
}
