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
}
