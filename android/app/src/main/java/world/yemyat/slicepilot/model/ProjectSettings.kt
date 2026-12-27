package world.yemyat.slicepilot.model

import org.json.JSONObject
import java.io.File
import java.util.zip.ZipFile
import kotlin.math.abs

data class ProjectPrintSettings(
    val supportEnabled: Boolean? = null,
    val supportStyle: String? = null,
    val layerHeight: Float? = null,
    val wallLoops: Int? = null,
    val topShellLayers: Int? = null,
    val bottomShellLayers: Int? = null,
    val infillDensity: Int? = null,
    val infillPattern: String? = null,
    val adhesion: String? = null,
    val bedType: String? = null,
    val brimWidth: Float? = null,
    val seamPosition: String? = null,
    val ironing: Boolean? = null,
    val supportOnPlateOnly: Boolean? = null,
    val supportThresholdAngle: Int? = null,
    val supportZDistance: Float? = null,
    val wallSpeed: Int? = null,
    val infillSpeed: Int? = null,
    val travelSpeed: Int? = null,
    val nozzleDiameter: Float? = null,
) {
    /** The file's layer height, unless it was chosen for another [nozzle]: the slicer leaves it out then, too (SlicePilotFileNozzle). */
    fun layerHeightFor(nozzle: Float): Float? =
        layerHeight?.takeIf {
            it > 0f && LayerHeights.fits(it, nozzle) && (nozzleDiameter == null || abs(nozzleDiameter - nozzle) <= 0.05f)
        }
}

object ProjectSettingsReader {
    private const val PROJECT_CONFIG = "Metadata/project_settings.config"

    fun read(file: File): ProjectPrintSettings? {
        if (!file.name.endsWith(".3mf", ignoreCase = true)) return null
        val json = try {
            ZipFile(file).use { zip ->
                val entry = zip.getEntry(PROJECT_CONFIG) ?: return null
                zip.getInputStream(entry).use { it.readBytes().toString(Charsets.UTF_8) }
            }
        } catch (_: Exception) {
            return null
        }
        return parse(json)
    }

    internal fun parse(json: String): ProjectPrintSettings? {
        val obj = try {
            JSONObject(json)
        } catch (_: Exception) {
            return null
        }

        fun str(vararg keys: String): String? {
            for (key in keys) {
                if (!obj.has(key)) continue
                val v = obj.optString(key, "").trim()
                if (v.isNotEmpty() && v != "null") return v
            }
            return null
        }

        fun bool(vararg keys: String): Boolean? = str(*keys)?.let {
            when (it.lowercase()) {
                "1", "true", "yes", "on" -> true
                "0", "false", "no", "off" -> false
                else -> it.toIntOrNull()?.let { n -> n != 0 }
            }
        }

        fun float(vararg keys: String): Float? = str(*keys)?.let {
            it.removeSuffix("%").removeSuffix("mm").trim().toFloatOrNull()?.takeIf { n -> n.isFinite() }
        }

        fun int(vararg keys: String): Int? = float(*keys)?.toInt()

        // One for each nozzle of the printer. As in the slicer the smallest one counts.
        val nozzles =
            obj.optJSONArray("nozzle_diameter")?.let { list -> List(list.length()) { list.optString(it) } }
                ?: str("nozzle_diameter")?.split(',').orEmpty()

        val supportType = str("support_type") ?: ""
        val supportStyleRaw = str("support_style") ?: ""
        val style = when {
            supportType.contains("tree", ignoreCase = true) ||
                supportStyleRaw.contains("organic", ignoreCase = true) ||
                supportStyleRaw.contains("tree", ignoreCase = true) -> "trees"
            supportStyleRaw.contains("snug", ignoreCase = true) -> "snug"
            supportType.isNotEmpty() || supportStyleRaw.isNotEmpty() -> "grid"
            else -> null
        }

        val adhesion = run {
            val raft = int("raft_layers")
            val brimType = str("brim_type")?.lowercase()
            val brim = float("brim_width")
            val skirtHeight = int("skirt_height")
            val skirtLoops = int("skirt_loops")
            val explicitBrim =
                when (brimType) {
                    "no_brim", "auto_brim" -> false
                    "painted" -> true
                    "outer_only", "inner_only", "outer_and_inner", "brim_ears" ->
                        brim == null || brim > 0f
                    else -> brim != null && brim > 0f
                }
            val skirtActive =
                when {
                    skirtLoops != null -> skirtLoops > 0 && (skirtHeight == null || skirtHeight > 0)
                    else -> skirtHeight != null && skirtHeight > 0
                }
            when {
                raft != null && raft > 0 -> "raft"
                explicitBrim -> "brim"
                skirtActive -> "skirt"
                brimType == "auto_brim" -> "auto"
                brimType == "no_brim" -> "none"
                raft == 0 && brim == 0f && !skirtActive && (skirtLoops == 0 || skirtHeight == 0) -> "none"
                else -> null
            }
        }

        return ProjectPrintSettings(
            supportEnabled = bool("enable_support"),
            supportStyle = style,
            layerHeight = float("layer_height"),
            wallLoops = int("wall_loops"),
            topShellLayers = int("top_shell_layers"),
            bottomShellLayers = int("bottom_shell_layers"),
            infillDensity = int("sparse_infill_density", "infill_density"),
            infillPattern = str("sparse_infill_pattern", "infill_pattern"),
            adhesion = adhesion,
            bedType = str("curr_bed_type"),
            brimWidth = float("brim_width"),
            seamPosition = str("seam_position")?.lowercase()?.takeIf {
                it in setOf("aligned", "aligned_back", "nearest", "back", "random")
            },
            ironing = str("ironing_type")?.let { it != "no ironing" },
            supportOnPlateOnly = bool("support_on_build_plate_only"),
            supportThresholdAngle = int("support_threshold_angle"),
            supportZDistance = float("support_top_z_distance"),
            wallSpeed = int("outer_wall_speed", "inner_wall_speed"),
            infillSpeed = int("sparse_infill_speed"),
            travelSpeed = int("travel_speed"),
            nozzleDiameter = nozzles.mapNotNull { it.trim().toFloatOrNull() }.filter { it.isFinite() && it > 0.05f }.minOrNull(),
        )
    }
}