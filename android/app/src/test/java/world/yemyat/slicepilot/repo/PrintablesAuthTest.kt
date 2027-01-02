package world.yemyat.slicepilot.repo

import android.content.SharedPreferences
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.lang.reflect.Proxy
import java.security.SecureRandom
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * The two ways SlicePilot can hold a Printables credential, proven without a browser or a password:
 *  - **email + password** (OAuth2's `password` grant): the request shape and how the account's answers
 *    are read - `Invalid credentials given.` is a message to show, `HTTP 400` is not,
 *  - **authorization code + PKCE** (what Prusa's own apps do): the RFC 7636 maths, the authorize
 *    request, the shape of the redirect answer, and the token payload the released app also reads.
 * The client id in these tests is a fixture, not ours: `PRINTABLES_OAUTH_CLIENT_ID` is a configured
 * secret (secrets/build.properties, which the repo guard keeps out of source), and what is under
 * test is the shape of the request, not which Prusa app the id belongs to.
 */
class PrintablesAuthTest {
    // ---- email + password (the route MakerWorld and Nexprint use too) -------------------------

    @Test
    fun passwordGrantAsksForTheAccountThePasswordAndTheClient() {
        val form =
            PrintablesAuth.passwordForm(
                clientId = "slicepilot-test-client",
                email = "  user@example.com ",
                password = "hunter2",
            )
        assertEquals("password", form["grant_type"])
        assertEquals("user@example.com", form["username"]) // the email is the username, trimmed
        assertEquals("hunter2", form["password"])
        assertEquals("slicepilot-test-client", form["client_id"])
    }

    /**
     * What the live endpoint actually answers to a wrong password (`400 invalid_grant /
     * "Invalid credentials given."`) - and the user has to be told that, not shown a status code.
     */
    @Test
    fun aRejectedPasswordBecomesTheAccountsOwnSentenceNotAStatusCode() {
        val body = """{"error":"invalid_grant","error_description":"Invalid credentials given."}"""
        val result = PrintablesAuth.loginResultFrom(status = 400, body = body, now = 1_000L)
        assertTrue(result is PrintablesLogin.Failure)
        assertEquals("Invalid credentials given.", (result as PrintablesLogin.Failure).message)
    }

    @Test
    fun aRefusedGrantTypeAndABodyWeCannotReadStillSaySomething() {
        assertEquals(
            "unsupported_grant_type",
            (
                PrintablesAuth.loginResultFrom(400, """{"error":"unsupported_grant_type"}""", 0L)
                    as PrintablesLogin.Failure
            ).message,
        )
        // An HTML error page from a proxy: no JSON, so the status is all there is to report.
        assertEquals(
            "account.prusa3d.com answered HTTP 500",
            (PrintablesAuth.loginResultFrom(500, "<html>oops</html>", 0L) as PrintablesLogin.Failure).message,
        )
    }

    @Test
    fun aTokenBearingAnswerIsASuccessAndKeepsItsExpiry() {
        val result =
            PrintablesAuth.loginResultFrom(
                200,
                """{"access_token":"a","refresh_token":"r","expires_in":3600}""",
                now = 1_000L,
            )
        val tokens = (result as PrintablesLogin.Success).tokens
        assertEquals("a", tokens.accessToken)
        assertEquals("r", tokens.refreshToken)
        assertEquals(3_601_000L, tokens.expiresAt)
        assertFalse(tokens.isExpired(now = 1_000L))
    }

    @Test
    fun a2xxWithoutAnAccessTokenIsNotASignedIn() {
        val result = PrintablesAuth.loginResultFrom(200, """{"token_type":"Bearer"}""", 0L)
        assertTrue(result is PrintablesLogin.Failure)
        assertEquals("account.prusa3d.com answered HTTP 200", (result as PrintablesLogin.Failure).message)
    }

    // ---- authorization code + PKCE (the flow Prusa's own apps use) -----------------------------

    /** RFC 7636 Appendix B pins this pair: a correct S256 implementation has no way to pass without it. */
    @Test
    fun pkceChallengeIsTheRfc7636TestVector() {
        val verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        assertEquals(
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
            PrintablesAuth.pkceChallenge(verifier),
        )
    }

    @Test
    fun generatedVerifierStaysInsideTheRfcAlphabetAndLength() {
        val verifier = PrintablesAuth.newCodeVerifier(SecureRandom())
        // 48 random bytes, base64url without padding: 64 chars, all of them legal PKCE characters.
        assertEquals(64, verifier.length)
        assertTrue(verifier.all { it.isLetterOrDigit() || it in "-._~" })
    }

    @Test
    fun authorizeUrlAsksForAnAuthorizationCodeWithClientRedirectAndPkce() {
        val url =
            PrintablesAuth.authorizeUrl(
                clientId = "slicepilot-test-client",
                redirectUri = "world.yemyat.slicepilot://oauth/callback",
                codeVerifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
                state = "xyz",
            )
        assertTrue(url.startsWith("https://account.prusa3d.com/o/authorize/?response_type=code"))
        assertTrue(url.contains("client_id=slicepilot-test-client"))
        // The redirect is a custom scheme, so it has to travel percent-encoded.
        assertTrue(url.contains("redirect_uri=world.yemyat.slicepilot%3A%2F%2Foauth%2Fcallback"))
        assertTrue(url.contains("code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"))
        assertTrue(url.contains("code_challenge_method=S256"))
        assertTrue(url.endsWith("state=xyz"))
    }

    @Test
    fun codeIsReadFromTheQueryAndFromTheFragment() {
        assertEquals(
            "abc123",
            PrintablesAuth.paramFrom("world.yemyat.slicepilot://oauth/callback?code=abc123&state=xyz", "code"),
        )
        assertEquals("abc123", PrintablesAuth.paramFrom("world.yemyat.slicepilot://oauth/callback#code=abc123", "code"))
        assertEquals("xyz", PrintablesAuth.paramFrom("world.yemyat.slicepilot://oauth/callback?code=a&state=xyz", "state"))
    }

    @Test
    fun aRefusedSignInAnswersWithAnErrorAndNoCode() {
        val url = "world.yemyat.slicepilot://oauth/callback?error=access_denied&state=xyz"
        assertNull(PrintablesAuth.paramFrom(url, "code"))
        assertEquals("access_denied", PrintablesAuth.paramFrom(url, "error"))
    }

    // ---- the browser's answer -------------------------------------------------------------------

    private val answer = "world.yemyat.slicepilot://oauth/callback?code=c&state=st"

    /** What is stored while a sign-in waits for the browser's answer. */
    private fun waitingPrefs(): SharedPreferences {
        val data = ConcurrentHashMap<String, Any>(mapOf("printables_pkce_verifier" to "v", "printables_oauth_state" to "st"))

        fun <T> fake(
            type: Class<T>,
            call: (self: Any, name: String, args: Array<Any?>) -> Any?,
        ): T = type.cast(Proxy.newProxyInstance(type.classLoader, arrayOf(type)) { self, method, args -> call(self, method.name, args ?: emptyArray()) })
        val editor =
            fake(SharedPreferences.Editor::class.java) { self, name, args ->
                when {
                    name.startsWith("put") -> self.also { data[args[0] as String] = args[1]!! }
                    name == "remove" -> self.also { data.remove(args[0]) }
                    else -> null
                }
            }
        return fake(SharedPreferences::class.java) { _, name, args -> if (name == "edit") editor else data[args[0]] ?: args[1] }
    }

    @Test
    fun theSameAnswerTwiceSignsInOnce() {
        val prefs = waitingPrefs()
        val sent = AtomicInteger()

        // Every open page of the app has its own.
        fun page() =
            PrintablesAuth(prefs, now = { 1_000L }) { _, _ ->
                val first = sent.incrementAndGet() == 1
                Thread.sleep(50)
                if (first) 200 to """{"access_token":"a"}""" else 400 to """{"error":"invalid_grant"}"""
            }
        val pool = Executors.newFixedThreadPool(2)
        val results = List(2) { pool.submit(Callable { page().completeSignIn(answer) }) }.map { it.get() }
        pool.shutdown()
        assertEquals(1, sent.get())
        assertEquals(1, results.count { it is PrintablesLogin.Success })
        assertEquals(1, results.count { it == null })
        assertEquals("a", page().stored?.accessToken)
    }

    @Test
    fun aRefusedCodeIsAMessageAndIsNotSentAgain() {
        val sent = AtomicInteger()
        val auth =
            PrintablesAuth(waitingPrefs()) { _, _ ->
                sent.incrementAndGet()
                400 to """{"error":"invalid_grant"}"""
            }
        assertEquals(PrintablesLogin.Failure("Prusa Account did not finish the sign-in."), auth.completeSignIn(answer))
        assertNull(auth.completeSignIn(answer))
        assertEquals(1, sent.get())
        assertNull(auth.stored)
    }

    @Test
    fun withoutAConnectionTheNextCopyOfTheAnswerStillWorks() {
        var online = false
        val auth =
            PrintablesAuth(waitingPrefs()) { _, form ->
                if (!online) throw IOException("Connection reset")
                assertEquals(mapOf("code" to "c", "code_verifier" to "v"), form.filterKeys { it.startsWith("code") })
                200 to """{"access_token":"a"}"""
            }
        assertEquals(PrintablesLogin.Failure("account.prusa3d.com could not be reached"), auth.completeSignIn(answer))
        online = true
        assertTrue(auth.completeSignIn(answer) is PrintablesLogin.Success)
    }

    @Test
    fun anAnswerThatDoesNotFitLeavesTheSignInWaiting() {
        val auth = PrintablesAuth(waitingPrefs()) { _, _ -> 200 to """{"access_token":"a"}""" }
        for (wrong in listOf("code=c&state=old", "error=access_denied&state=st", "state=st")) {
            assertTrue(wrong, auth.completeSignIn("world.yemyat.slicepilot://oauth/callback?$wrong") is PrintablesLogin.Failure)
        }
        assertNull(auth.stored)
        assertTrue(auth.completeSignIn(answer) is PrintablesLogin.Success)
    }

    // ---- the token endpoint's payload -----------------------------------------------------------

    @Test
    fun tokenResponseIsReadWithTheFieldsThePrusaAppReads() {
        val json =
            JSONObject("""{"access_token":"a","refresh_token":"r","expires_in":3600,"token_type":"Bearer"}""")
        val tokens = PrintablesTokens.fromJson(json, now = 1_000L)!!
        assertEquals("a", tokens.accessToken)
        assertEquals("r", tokens.refreshToken)
        assertEquals(3_601_000L, tokens.expiresAt) // now + expires_in, not the server's clock alone
        assertFalse(tokens.isExpired(now = 1_000L))
        // Inside the grace window the token counts as gone, so nothing starts a call on it.
        assertTrue(tokens.isExpired(now = 3_600_000L))
        assertTrue(tokens.isExpired(now = 9_000_000L))
    }

    @Test
    fun aLongLivedTokenWithoutExpiryIsNeverDeclaredExpired() {
        val tokens = PrintablesTokens.fromJson(JSONObject("""{"access_token":"a"}"""), now = 1_000L)!!
        assertEquals(PrintablesTokens.EXPIRES_UNKNOWN, tokens.expiresAt)
        assertNull(tokens.refreshToken)
        assertFalse(tokens.isExpired(now = Long.MAX_VALUE / 2))
    }

    @Test
    fun aResponseWithoutAnAccessTokenIsNotASession() {
        assertNull(PrintablesTokens.fromJson(JSONObject("""{"token_type":"Bearer"}"""), now = 1_000L))
    }

    @Test
    fun socialLoginUrlWrapsTheWholeAuthorizeRequestInNext() {
        val url =
            PrintablesAuth.socialLoginUrl(
                service = "google",
                clientId = "client",
                redirectUri = "example://login",
                codeVerifier = "v".repeat(43),
                state = "st",
            )
        assertTrue(url.startsWith("https://account.prusa3d.com/login/google?next="))
        // Exactly one top-level parameter: every & of the authorize request is encoded inside next.
        val query = url.substringAfter('?')
        assertFalse(query.contains('&'))
        val next = java.net.URLDecoder.decode(query.removePrefix("next="), "UTF-8")
        assertTrue(next.startsWith("/o/authorize/?response_type=code"))
        assertTrue(next.contains("client_id=client"))
        assertTrue(next.contains("redirect_uri=example%3A%2F%2Flogin"))
        assertTrue(next.contains("code_challenge_method=S256"))
        assertTrue(next.contains("state=st"))
    }

    @Test
    fun appCallbackMatchesOwnSchemeAndTheConfiguredRedirectOnly() {
        assertTrue(PrintablesAuth.isAppCallback("world.yemyat.slicepilot://oauth/callback?code=x", ""))
        assertTrue(PrintablesAuth.isAppCallback("example://login?code=x&state=s", "example://login"))
        assertFalse(PrintablesAuth.isAppCallback("example://login?code=x", ""))
        assertFalse(PrintablesAuth.isAppCallback("example://other?code=x", "example://login"))
        assertFalse(PrintablesAuth.isAppCallback("world.yemyat.slicepilot://social/google?token=x", "example://login"))
    }

    @Test
    fun aCallbackWithNoSignInWaitingIsStashedNotDropped() {
        PrintablesAuth.clearCallback()
        PrintablesAuth.takeStashedCallback()
        assertTrue(PrintablesAuth.deliverCallback("example://login?code=late"))
        assertEquals("example://login?code=late", PrintablesAuth.takeStashedCallback())
        assertNull(PrintablesAuth.takeStashedCallback())
    }
}
