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
}
