package world.yemyat.slicepilot.model

import kotlin.math.roundToInt

enum class GcodeSafetySeverity {
    WARNING,
    CRITICAL,
}

data class GcodeSafetyWarning(
    val severity: GcodeSafetySeverity,
    val title: String,
    val detail: String,
)

/**
 * Pure static pre-print safety checks over a parsed [GcodePreview] and the active printer's
 * build volume and thermal limits. Catches out-of-bounds toolpaths, extreme temperatures,
 * missing heat commands, or empty/corrupt G-code before upload.
 */
object GcodeSafetyValidator {
    private const val BOUNDS_TOLERANCE_MM = 2.0f
    private const val MIN_PLAUSIBLE_NOZZLE_C = 150f
    const val DEFAULT_MAX_NOZZLE_C = 320f
    const val DEFAULT_MAX_BED_C = 120f

    fun validate(
        preview: GcodePreview,
        bedWidthMm: Float? = null,
        bedDepthMm: Float? = null,
        bedHeightMm: Float? = null,
        maxNozzleTempC: Float = DEFAULT_MAX_NOZZLE_C,
        maxBedTempC: Float = DEFAULT_MAX_BED_C,
    ): List<GcodeSafetyWarning> {
        val out = ArrayList<GcodeSafetyWarning>()

        if (preview.layers.isEmpty()) {
            out.add(
                GcodeSafetyWarning(
                    severity = GcodeSafetySeverity.CRITICAL,
                    title = "No printable layers found",
                    detail = "This G-code contains no extruded toolpaths.",
                ),
            )
            return out
        }

        val metrics = preview.safetyMetrics

        // Build-volume bounds checks (only when a printer profile volume is known).
        if (bedWidthMm != null && bedDepthMm != null && bedWidthMm > 0f && bedDepthMm > 0f) {
            val outX = preview.minX < -BOUNDS_TOLERANCE_MM || preview.maxX > bedWidthMm + BOUNDS_TOLERANCE_MM
            val outY = preview.minY < -BOUNDS_TOLERANCE_MM || preview.maxY > bedDepthMm + BOUNDS_TOLERANCE_MM
            if (outX || outY) {
                val axes =
                    buildList {
                        if (outX) add("X ${preview.minX.roundToInt()}..${preview.maxX.roundToInt()} mm (bed 0..${bedWidthMm.roundToInt()})")
                        if (outY) add("Y ${preview.minY.roundToInt()}..${preview.maxY.roundToInt()} mm (bed 0..${bedDepthMm.roundToInt()})")
                    }.joinToString(", ")
                out.add(
                    GcodeSafetyWarning(
                        severity = GcodeSafetySeverity.CRITICAL,
                        title = "Exceeds build plate",
                        detail = axes,
                    ),
                )
            }
        }
        if (bedHeightMm != null && bedHeightMm > 0f && preview.maxZ > bedHeightMm + BOUNDS_TOLERANCE_MM) {
            out.add(
                GcodeSafetyWarning(
                    severity = GcodeSafetySeverity.CRITICAL,
                    title = "Exceeds max print height",
                    detail = "Top layer reaches ${String.format("%.1f", preview.maxZ)} mm (limit ${bedHeightMm.roundToInt()} mm).",
                ),
            )
        }

        // Thermal checks.
        val nozzleMax = metrics.maxNozzleTempC
        if (nozzleMax != null) {
            if (nozzleMax > maxNozzleTempC) {
                out.add(
                    GcodeSafetyWarning(
                        severity = GcodeSafetySeverity.CRITICAL,
                        title = "Nozzle temperature too high",
                        detail = "Commands ${nozzleMax.roundToInt()}°C (safe limit ${maxNozzleTempC.roundToInt()}°C).",
                    ),
                )
            } else if (nozzleMax < MIN_PLAUSIBLE_NOZZLE_C) {
                out.add(
                    GcodeSafetyWarning(
                        severity = GcodeSafetySeverity.WARNING,
                        title = "Unusually low nozzle temperature",
                        detail = "Highest nozzle target is ${nozzleMax.roundToInt()}°C.",
                    ),
                )
            }
        } else if (!metrics.hasStartMacro) {
            out.add(
                GcodeSafetyWarning(
                    severity = GcodeSafetySeverity.WARNING,
                    title = "No nozzle heating command found",
                    detail = "No M104/M109 target detected; confirm your printer heats automatically.",
                ),
            )
        }

        val bedMax = metrics.maxBedTempC
        if (bedMax != null && bedMax > maxBedTempC) {
            out.add(
                GcodeSafetyWarning(
                    severity = GcodeSafetySeverity.CRITICAL,
                    title = "Bed temperature too high",
                    detail = "Commands ${bedMax.roundToInt()}°C (safe limit ${maxBedTempC.roundToInt()}°C).",
                ),
            )
        }

        if (metrics.malformedCoordCount > 0) {
            out.add(
                GcodeSafetyWarning(
                    severity = GcodeSafetySeverity.WARNING,
                    title = "Skipped malformed coordinates",
                    detail = "${metrics.malformedCoordCount} invalid coordinate token(s) were ignored during preview.",
                ),
            )
        }

        return out
    }
}
