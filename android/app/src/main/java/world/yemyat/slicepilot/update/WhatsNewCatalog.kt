package world.yemyat.slicepilot.update

import android.content.Context
import android.content.SharedPreferences

enum class WhatsNewIcon {
    TEXT_ENGRAVE,
    GCODE_PREVIEW,
    MULTI_PLATE,
    RESIZE_LEVEL,
    COSMOS_KLIPPER,
    AMS_CUSTOMIZER,
}

data class WhatsNewEntry(
    val versionCode: Int,
    val versionLabel: String,
    val title: String,
    val description: String,
    val icon: WhatsNewIcon,
    val badge: String? = null,
)

data class WhatsNewPresentation(
    val currentVersionName: String,
    val previousVersionName: String?,
    val entries: List<WhatsNewEntry>,
    val isRecentHighlightsFallback: Boolean,
)

/**
 * Curated changelog entries ordered newest-first.
 *
 * When a user upgrades from a tracked version (`whats_new_last_version_code`), SlicePilot shows
 * every feature added strictly between their previous version and the current build. When a user
 * upgrades from an older version before tracking existed, we show the top [RECENT_HIGHLIGHTS_LIMIT]
 * recent highlights instead so they still discover major additions without seeing ancient history.
 */
object WhatsNewCatalog {
    const val RECENT_HIGHLIGHTS_LIMIT = 4

    val ENTRIES: List<WhatsNewEntry> =
        listOf(
            WhatsNewEntry(
                versionCode = 69,
                versionLabel = "v1.15",
                title = "3D Text Engraving & Embossing",
                description =
                    "Tap any surface in Edit 3D to carve or raise custom text with 4 print-ready fonts, " +
                        "Size/Depth/Angle sliders, 1 mm surface nudging, and AMS filament colors.",
                icon = WhatsNewIcon.TEXT_ENGRAVE,
                badge = "NEW · PRO FREE",
            ),
            WhatsNewEntry(
                versionCode = 66,
                versionLabel = "v1.14",
                title = "Upgraded 3D G-code Preview",
                description =
                    "Inspect Line Type & Speed heatmaps, active-layer travel lines, 1-layer isolation, " +
                        "nozzle path scrubbing, and pre-print safety checks.",
                icon = WhatsNewIcon.GCODE_PREVIEW,
            ),
            WhatsNewEntry(
                versionCode = 63,
                versionLabel = "v1.13",
                title = "Multi-Plate 3MF, Auto-Orient & Presets",
                description =
                    "Switch plates inside multi-plate 3MF projects, auto-orient for the best flat base, " +
                        "save custom slicer presets, and share G-code files.",
                icon = WhatsNewIcon.MULTI_PLATE,
            ),
            WhatsNewEntry(
                versionCode = 60,
                versionLabel = "v1.12",
                title = "Model Resizing & Bed Leveling",
                description =
                    "Scale uniformly or per axis in millimeters with Fit to plate, and run pre-print " +
                        "or standalone bed leveling right from the app.",
                icon = WhatsNewIcon.RESIZE_LEVEL,
            ),
            WhatsNewEntry(
                versionCode = 53,
                versionLabel = "v1.11",
                title = "OpenCentauri COSMOS & Klipper",
                description =
                    "Print over local Wi-Fi to Moonraker/COSMOS printers with live telemetry, MJPEG camera, " +
                        "and mid-print Skip Part (exclude_object).",
                icon = WhatsNewIcon.COSMOS_KLIPPER,
            ),
            WhatsNewEntry(
                versionCode = 49,
                versionLabel = "v1.10",
                title = "Multi-Colour AMS & Parametric Customizer",
                description =
                    "Map multi-colour 3MF models to Centauri Carbon 2 AMS spools and customize MakerWorld " +
                        "parametric models directly on your phone.",
                icon = WhatsNewIcon.AMS_CUSTOMIZER,
            ),
        )

    fun cleanVersionName(raw: String): String =
        raw.trim().removeSuffix("-android").removePrefix("v").ifBlank { raw.trim() }

    /**
     * Resolve what (if anything) to show on launch.
     *
     * - Known previous version (`previousVersionCode > 0`): returns all entries with
     *   `versionCode in (previousVersionCode + 1)..currentVersionCode`, or null if none.
     * - Unknown previous version (`previousVersionCode <= 0`) on an upgraded install: returns up to
     *   [RECENT_HIGHLIGHTS_LIMIT] recent highlights with `versionCode <= currentVersionCode`.
     * - Brand-new fresh install: returns null (caller persists current version so future upgrades work).
     */
    fun resolve(
        currentVersionCode: Int,
        currentVersionName: String,
        previousVersionCode: Int,
        previousVersionName: String?,
        isUpgradedFromUntrackedVersion: Boolean,
        catalog: List<WhatsNewEntry> = ENTRIES,
    ): WhatsNewPresentation? {
        val currentClean = cleanVersionName(currentVersionName)
        if (previousVersionCode > 0) {
            if (previousVersionCode >= currentVersionCode) return null
            val delta =
                catalog.filter { it.versionCode in (previousVersionCode + 1)..currentVersionCode }
            if (delta.isEmpty()) return null
            val prevClean = previousVersionName?.let(::cleanVersionName)?.takeIf { it.isNotBlank() }
            return WhatsNewPresentation(
                currentVersionName = currentClean,
                previousVersionName = prevClean,
                entries = delta,
                isRecentHighlightsFallback = false,
            )
        }

        if (!isUpgradedFromUntrackedVersion) return null
        val highlights =
            catalog
                .filter { it.versionCode <= currentVersionCode }
                .take(RECENT_HIGHLIGHTS_LIMIT)
        if (highlights.isEmpty()) return null
        return WhatsNewPresentation(
            currentVersionName = currentClean,
            previousVersionName = null,
            entries = highlights,
            isRecentHighlightsFallback = true,
        )
    }
}

class WhatsNewStore(
    private val prefs: SharedPreferences,
) {
    /**
     * Inspect stored version + package install/update timestamps to decide whether to show the
     * What's New dialog. Fresh installs are silently stamped with the current version so their
     * next update knows the exact version they upgraded from.
     */
    fun checkForLaunch(
        context: Context,
        currentVersionCode: Int,
        currentVersionName: String,
    ): WhatsNewPresentation? {
        val prevCode = prefs.getInt(KEY_LAST_VERSION_CODE, -1)
        val prevName = prefs.getString(KEY_LAST_VERSION_NAME, null)
        val upgradedUntracked =
            if (prevCode <= 0) {
                hasPriorUserPrefs() || packageWasUpdated(context)
            } else {
                false
            }
        val presentation =
            WhatsNewCatalog.resolve(
                currentVersionCode = currentVersionCode,
                currentVersionName = currentVersionName,
                previousVersionCode = prevCode,
                previousVersionName = prevName,
                isUpgradedFromUntrackedVersion = upgradedUntracked,
            )
        if (presentation == null && prevCode != currentVersionCode) {
            markSeen(currentVersionCode, currentVersionName)
        }
        return presentation
    }

    fun markSeen(
        currentVersionCode: Int,
        currentVersionName: String,
    ) {
        prefs
            .edit()
            .putInt(KEY_LAST_VERSION_CODE, currentVersionCode)
            .putString(KEY_LAST_VERSION_NAME, WhatsNewCatalog.cleanVersionName(currentVersionName))
            .apply()
    }

    private fun hasPriorUserPrefs(): Boolean {
        val keys = prefs.all.keys
        return keys.any { key ->
            key != KEY_LAST_VERSION_CODE &&
                key != KEY_LAST_VERSION_NAME &&
                key != "notifications_asked" &&
                key != "notifications_denied"
        }
    }

    private fun packageWasUpdated(context: Context): Boolean =
        try {
            val info = context.packageManager.getPackageInfo(context.packageName, 0)
            info.lastUpdateTime > info.firstInstallTime + 60_000L
        } catch (_: Exception) {
            false
        }

    companion object {
        internal const val KEY_LAST_VERSION_CODE = "whats_new_last_version_code"
        internal const val KEY_LAST_VERSION_NAME = "whats_new_last_version_name"
    }
}
