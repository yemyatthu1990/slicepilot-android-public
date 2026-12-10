package world.yemyat.slicepilot.cloud.auth

/**
 * Resolves which Elegoo `clientId` should be sent on `/account-auth/token/refresh`.
 *
 * Elegoo's account-center tracks sessions per `(account, clientId)`. When the app migrates from a
 * legacy client slot (such as Matrix mobile) to a separate web slot (`account`) so Matrix stays
 * signed in, existing installs may still hold a refresh token minted under the legacy clientId.
 * Recording the minting `clientId` alongside the token lets legacy sessions keep refreshing while
 * every new sign-in uses [currentClientId].
 */
object CloudSessionClientId {
    private val SAFE_CLIENT_ID_REGEX = Regex("^[A-Za-z0-9._-]{1,64}$")

    /**
     * Validates an optional remote override for `clientId`, falling back to [fallback] whenever
     * the override is null, blank, or contains unexpected characters.
     */
    fun sanitizeClientId(
        override: String?,
        fallback: String,
    ): String {
        val candidate = override?.trim().orEmpty()
        if (candidate.isNotEmpty() && SAFE_CLIENT_ID_REGEX.matches(candidate)) {
            return candidate
        }
        return fallback.trim()
    }

    fun resolveForRefresh(
        storedClientId: String?,
        currentClientId: String,
        legacyClientId: String,
    ): String {
        val stored = storedClientId?.trim().orEmpty()
        if (stored.isNotEmpty()) return stored
        val legacy = legacyClientId.trim()
        if (legacy.isNotEmpty()) return legacy
        return currentClientId.trim()
    }

    /**
     * When refreshing with [attemptedClientId] fails and it differed from [currentClientId], return
     * [currentClientId] as a one-shot fallback; otherwise null.
     */
    fun fallbackForRefresh(
        attemptedClientId: String,
        currentClientId: String,
    ): String? {
        val current = currentClientId.trim()
        if (current.isEmpty() || attemptedClientId.trim() == current) return null
        return current
    }

    /** "current", "legacy" or "unknown": which clientId slot a stored session was minted in. */
    fun slotOf(
        storedClientId: String?,
        currentClientId: String,
    ): String {
        val stored = storedClientId?.trim().orEmpty()
        return when {
            stored.isEmpty() -> "unknown"
            stored == currentClientId.trim() -> "current"
            else -> "legacy"
        }
    }
}
