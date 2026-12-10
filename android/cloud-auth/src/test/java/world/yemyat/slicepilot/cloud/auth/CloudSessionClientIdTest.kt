package world.yemyat.slicepilot.cloud.auth

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class CloudSessionClientIdTest {
    @Test
    fun `resolveForRefresh prefers stored clientId when present`() {
        assertEquals(
            "account",
            CloudSessionClientId.resolveForRefresh(
                storedClientId = "account",
                currentClientId = "account",
                legacyClientId = "legacy-app",
            ),
        )
        assertEquals(
            "legacy-app",
            CloudSessionClientId.resolveForRefresh(
                storedClientId = " legacy-app ",
                currentClientId = "account",
                legacyClientId = "other",
            ),
        )
    }

    @Test
    fun `resolveForRefresh falls back to legacy clientId for pre-migration tokens`() {
        assertEquals(
            "legacy-app",
            CloudSessionClientId.resolveForRefresh(
                storedClientId = null,
                currentClientId = "account",
                legacyClientId = "legacy-app",
            ),
        )
        assertEquals(
            "legacy-app",
            CloudSessionClientId.resolveForRefresh(
                storedClientId = "   ",
                currentClientId = "account",
                legacyClientId = " legacy-app ",
            ),
        )
    }

    @Test
    fun `resolveForRefresh uses current clientId when stored and legacy are blank`() {
        assertEquals(
            "account",
            CloudSessionClientId.resolveForRefresh(
                storedClientId = null,
                currentClientId = "account",
                legacyClientId = "",
            ),
        )
    }

    @Test
    fun `sanitizeClientId accepts safe overrides and rejects blank or unsafe values`() {
        assertEquals("Nexprint", CloudSessionClientId.sanitizeClientId("  Nexprint  ", "account"))
        assertEquals("account", CloudSessionClientId.sanitizeClientId(null, "account"))
        assertEquals("account", CloudSessionClientId.sanitizeClientId("   ", "account"))
        assertEquals("account", CloudSessionClientId.sanitizeClientId("bad value!", "account"))
        assertEquals("account", CloudSessionClientId.sanitizeClientId("a/b?c=1", "account"))
        assertEquals("account", CloudSessionClientId.sanitizeClientId("x".repeat(65), "account"))
    }

    @Test
    fun `fallbackForRefresh returns current clientId only when attempted differs`() {
        assertEquals(
            "account",
            CloudSessionClientId.fallbackForRefresh(
                attemptedClientId = "legacy-app",
                currentClientId = "account",
            ),
        )
        assertNull(
            CloudSessionClientId.fallbackForRefresh(
                attemptedClientId = "account",
                currentClientId = "account",
            ),
        )
        assertNull(
            CloudSessionClientId.fallbackForRefresh(
                attemptedClientId = "legacy-app",
                currentClientId = "  ",
            ),
        )
    }

    @Test
    fun slotOfNamesTheSessionSlot() {
        assertEquals("unknown", CloudSessionClientId.slotOf(null, "account"))
        assertEquals("unknown", CloudSessionClientId.slotOf("  ", "account"))
        assertEquals("current", CloudSessionClientId.slotOf(" account ", "account"))
        assertEquals("legacy", CloudSessionClientId.slotOf("legacy-app", "account"))
    }
}
