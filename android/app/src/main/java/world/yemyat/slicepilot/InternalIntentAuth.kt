package world.yemyat.slicepilot

import android.content.Intent
import java.io.File
import java.security.MessageDigest
import java.security.SecureRandom

/**
 * Gates internal [MainActivity] intent extras (`open_preview`, `gcode_path`, `model_path`,
 * `open_print_monitor`, `open_device_status`, `print_action`) behind a per-process random
 * nonce so external apps cannot forge exported-activity intents to open arbitrary file paths
 * or trigger printer control actions.
 */
internal object InternalIntentAuth {
    const val EXTRA_INTERNAL_NONCE = "world.yemyat.slicepilot.INTERNAL_NONCE"

    val processNonce: String = generateNonce()

    private fun generateNonce(): String {
        val bytes = ByteArray(16)
        SecureRandom().nextBytes(bytes)
        return bytes.joinToString("") { "%02x".format(it) }
    }

    fun sign(intent: Intent): Intent = intent.putExtra(EXTRA_INTERNAL_NONCE, processNonce)

    fun isAuthorized(intent: Intent?): Boolean =
        isValidNonce(intent?.getStringExtra(EXTRA_INTERNAL_NONCE), processNonce)

    fun isValidNonce(
        candidate: String?,
        expected: String = processNonce,
    ): Boolean {
        if (candidate.isNullOrEmpty() || expected.isEmpty()) return false
        return MessageDigest.isEqual(
            candidate.toByteArray(Charsets.UTF_8),
            expected.toByteArray(Charsets.UTF_8),
        )
    }

    /**
     * Confines an internal file path extra to SlicePilot's own [cacheDir] or [filesDir].
     * Returns the canonical absolute path if inside app-owned storage, or null otherwise.
     */
    fun sanitizeAppPath(
        rawPath: String?,
        cacheDir: File,
        filesDir: File,
    ): String? {
        if (rawPath.isNullOrBlank()) return null
        val canonicalFile = runCatching { File(rawPath).canonicalFile }.getOrNull() ?: return null
        val allowedRoots =
            listOfNotNull(
                runCatching { cacheDir.canonicalFile }.getOrNull(),
                runCatching { filesDir.canonicalFile }.getOrNull(),
            )
        return if (allowedRoots.any { isStrictlyUnder(canonicalFile, it) }) {
            canonicalFile.path
        } else {
            null
        }
    }

    private fun isStrictlyUnder(
        file: File,
        root: File,
    ): Boolean {
        val rootPath = root.path.trimEnd(File.separatorChar) + File.separatorChar
        return file.path.startsWith(rootPath)
    }
}
