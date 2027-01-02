package world.yemyat.slicepilot.repo

import android.content.SharedPreferences
import com.sun.net.httpserver.HttpServer
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.URL
import java.util.Base64
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

/** Signing in to Orca Cloud and reading profiles from it, against a pretend one. */
class OrcaCloudTest {
    private val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
    private val requests = mutableListOf<String>()
    private val prefs = MemoryPrefs()

    /** What the pretend Orca Cloud knows. */
    private var validAccess = "access-1"
    private var validRefresh = "refresh-1"
    private var expectedChallenge = ""
    private var refreshAnswer = 200
    private var pullAnswer = 200
    private var upserts = "[]"

    private lateinit var cloud: OrcaCloud

    @Before
    fun start() {
        server.createContext("/") { exchange ->
            val body = exchange.requestBody.bufferedReader().readText()
            val uri = exchange.requestURI.toString()
            synchronized(requests) { requests += "${exchange.requestMethod} $uri" }
            val (code, answer) =
                when {
                    uri.endsWith("grant_type=pkce") -> {
                        val json = JSONObject(body)
                        val proven = OrcaCloud.challenge(json.getString("code_verifier")) == expectedChallenge
                        if (proven && json.getString("auth_code") == "the-code") 200 to tokens() else 400 to "{}"
                    }
                    uri.endsWith("grant_type=refresh_token") ->
                        if (refreshAnswer == 200 && JSONObject(body).getString("refresh_token") == validRefresh) {
                            validAccess = "access-2"
                            validRefresh = "refresh-2"
                            200 to tokens()
                        } else {
                            (if (refreshAnswer == 200) 400 else refreshAnswer) to "{}"
                        }
                    uri == "/api/v1/sync/pull" ->
                        if (exchange.requestHeaders.getFirst("Authorization") != "Bearer $validAccess") {
                            401 to "{}"
                        } else {
                            pullAnswer to """{"next_cursor":1,"upserts":$upserts,"deletes":[]}"""
                        }
                    uri.startsWith("/auth/v1/logout") -> 204 to ""
                    else -> 404 to "{}"
                }
            val bytes = answer.toByteArray()
            exchange.sendResponseHeaders(code, if (code == 204) -1 else bytes.size.toLong())
            exchange.responseBody.use { if (code != 204) it.write(bytes) }
        }
        server.start()
        val base = "http://127.0.0.1:${server.address.port}"
        cloud = OrcaCloud(prefs, "SlicePilot/test", authUrl = base, apiUrl = base, now = { 1_000_000_000L })
    }

    @After
    fun stop() = server.stop(0)

    private fun tokens() =
        """{"access_token":"$validAccess","refresh_token":"$validRefresh","user":{"id":"u","user_metadata":{"display_name":"Ann"}}}"""

    private fun signedIn(access: String = "access-1") = cloud.save(OrcaCloud.Session(access, "refresh-1", "Ann"))

    @Test
    fun theBrowsersCodeBecomesASession() =
        runBlocking {
            val attempt = OrcaCloud.Attempt()
            expectedChallenge = JSONObject(attempt.loginConfig(41172)).getJSONObject("pkce").getString("code_challenge")
            cloud.signIn("the-code", attempt)
            assertEquals(OrcaCloud.Session("access-1", "refresh-1", "Ann"), cloud.session)
        }

    @Test
    fun theLoginPageNeverGetsTheVerifier() {
        val attempt = OrcaCloud.Attempt()
        val config = attempt.loginConfig(5000)
        assertFalse(config.contains(attempt.verifier))
        assertEquals("http://localhost:5000/callback", JSONObject(config).getJSONObject("pkce").getString("redirect_uri"))
    }

    @Test
    fun anAnswerToAnotherSignInIsIgnored() {
        val attempt = OrcaCloud.Attempt()
        assertEquals(
            BambuSocialLogin.CallbackResult.Ticket("a b"),
            attempt.parseCallback("/callback?orca_state=${attempt.state}&code=a%20b"),
        )
        assertNull(attempt.parseCallback("/callback?orca_state=other&code=x"))
        assertNull(attempt.parseCallback("/callback?code=x"))
        assertNull(attempt.parseCallback("/favicon.ico"))
        assertTrue(attempt.parseCallback("/callback?error=access_denied") is BambuSocialLogin.CallbackResult.Error)

        val page = JSONObject("""{"token":"t","refresh_token":"r","nickname":"","name":"Ann","state":"${attempt.state}"}""")
        assertEquals(OrcaCloud.Session("t", "r", "Ann"), attempt.parseLogin(page))
        assertNull(attempt.parseLogin(page.put("state", "other")))
    }

    @Test
    fun theLocalhostPageHandsTheCodeOver() {
        val attempt = OrcaCloud.Attempt()
        val got = CompletableFuture<BambuSocialLogin.CallbackResult>()
        BambuLoopbackServer(preferredPort = 0, parse = attempt::parseCallback) { got.complete(it) }.use { page ->
            val conn = URL("http://127.0.0.1:${page.port}/callback?orca_state=${attempt.state}&code=c").openConnection() as HttpURLConnection
            conn.instanceFollowRedirects = false
            assertEquals(302, conn.responseCode)
            assertEquals(BambuSocialLogin.CallbackResult.Ticket("c"), got.get(5, TimeUnit.SECONDS))
        }
    }

    @Test
    fun profilesComeWithoutThePrintersAddressAndPassword() =
        runBlocking {
            signedIn()
            upserts =
                """[{"id":"1","name":"Mine","content":{"type":"printer","inherits":"A","print_host":"10.0.0.5","printhost_apikey":"k"}},
                   {"id":"2","name":"Broken"},{"id":"3","content":{"name":"PLA","nozzle_temperature":"215"}}]"""
            val got = cloud.profiles()
            assertEquals(listOf("Mine", "PLA"), got.map { it.name })
            assertEquals(setOf("type", "inherits", "name"), JSONObject(got[0].json).keys().asSequence().toSet())
            assertEquals("215", JSONObject(got[1].json).getString("nozzle_temperature"))
            assertEquals(listOf("GET /api/v1/sync/pull"), requests)
        }

    @Test
    fun anOldTokenIsRenewedOnceAndTheNewPairKept() =
        runBlocking {
            signedIn()
            validAccess = "access-9" // refused although it does not say it is old
            cloud.profiles()
            assertEquals(OrcaCloud.Session("access-2", "refresh-2", "Ann"), cloud.session)

            requests.clear()
            val expired = "h." + Base64.getUrlEncoder().withoutPadding().encodeToString("""{"exp":1000000}""".toByteArray()) + ".s"
            validRefresh = "refresh-1"
            signedIn(expired)
            cloud.profiles()
            // Renewed before asking, not after a refusal.
            assertEquals(listOf("POST /auth/v1/token?grant_type=refresh_token", "GET /api/v1/sync/pull"), requests)
        }

    @Test
    fun aRefusedRenewalSignsOutButATroubledServerDoesNot() {
        signedIn()
        validAccess = "access-9"
        refreshAnswer = 503
        assertEquals(503, assertThrows(OrcaCloud.HttpException::class.java) { runBlocking { cloud.profiles() } }.code)
        assertNotNull(cloud.session)
        refreshAnswer = 400
        assertThrows(OrcaCloud.SignedOutException::class.java) { runBlocking { cloud.profiles() } }
        assertNull(cloud.session)
    }

    @Test
    fun signingOutForgetsTheSessionEvenWithoutAServer() {
        signedIn()
        runBlocking { cloud.signOut() }
        assertNull(cloud.session)
        assertEquals(listOf("POST /auth/v1/logout?scope=local"), requests)
        signedIn()
        server.stop(0)
        runBlocking { cloud.signOut() }
        assertNull(cloud.session)
    }

    @Test
    fun onlyOrcasOwnPagesAreTrusted() {
        assertTrue(OrcaCloud.isLoginPage("https://cloud.orcaslicer.com/orcaslicer-login?lang=de"))
        assertFalse(OrcaCloud.isLoginPage("https://cloud.orcaslicer.com.evil.example/orcaslicer-login"))
        assertFalse(OrcaCloud.isLoginPage("https://cloud.orcaslicer.com@evil.example/"))
        assertFalse(OrcaCloud.isLoginPage("http://cloud.orcaslicer.com/"))
        assertFalse(OrcaCloud.isLoginPage(null))
        assertTrue(OrcaCloud.isBrowserSignIn("https://auth.orcaslicer.com/auth/v1/authorize?provider=google"))
        assertFalse(OrcaCloud.isBrowserSignIn("https://auth.orcaslicer.com/auth/v1/logout"))
        assertFalse(OrcaCloud.isBrowserSignIn("intent://auth.orcaslicer.com/auth/v1/authorize"))
    }

    private class MemoryPrefs : SharedPreferences {
        private val map = HashMap<String, Any?>()

        override fun getAll(): MutableMap<String, *> = map

        override fun getString(key: String, defValue: String?) = map[key] as? String ?: defValue

        override fun getStringSet(key: String, defValues: MutableSet<String>?) = defValues

        override fun getInt(key: String, defValue: Int) = defValue

        override fun getLong(key: String, defValue: Long) = defValue

        override fun getFloat(key: String, defValue: Float) = defValue

        override fun getBoolean(key: String, defValue: Boolean) = defValue

        override fun contains(key: String) = key in map

        override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit

        override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit

        override fun edit(): SharedPreferences.Editor =
            object : SharedPreferences.Editor {
                override fun putString(key: String, value: String?) = apply { map[key] = value }

                override fun putStringSet(key: String, values: MutableSet<String>?) = this

                override fun putInt(key: String, value: Int) = this

                override fun putLong(key: String, value: Long) = this

                override fun putFloat(key: String, value: Float) = this

                override fun putBoolean(key: String, value: Boolean) = this

                override fun remove(key: String) = apply { map.remove(key) }

                override fun clear() = apply { map.clear() }

                override fun commit() = true

                override fun apply() = Unit
            }
    }
}
