package world.yemyat.slicepilot.model

import android.content.Context
import android.content.res.AssetManager
import org.json.JSONObject

/**
 * Reads machine metadata (bed build volume & extruder/multi-material count) across ALL bundled
 * vendor directories under `assets/profiles/<vendor>/machine/`, resolving OrcaSlicer `inherits`
 * chains so multi-vendor profiles (Snapmaker, Bambu Lab, Creality, Prusa, FlashForge, Anycubic,
 * Voron, Qidi, Custom, Elegoo) all report accurate dimensions and tool counts.
 */
object BundledProfileCatalog {
    /** The G-code of a one-nozzle machine that loads the filaments: at the start, and at each change. */
    data class ToolGcode(
        val start: String,
        val change: String,
    )

    data class MachineMetadata(
        val minX: Float,
        val minY: Float,
        val maxX: Float,
        val maxY: Float,
        val height: Float,
        val extruderCount: Int,
        val toolGcode: ToolGcode? = null,
        /** Where the plate starts in the G-code: 0,0 can be its middle, and the nozzle can sit beside the point the printer moves. */
        val originX: Float = minX,
        val originY: Float = minY,
        /** The slicer preset the maker starts with. */
        val defaultProcess: String? = null,
        /** The filament preset the maker starts with. */
        val defaultFilament: String? = null,
        /** The first nozzle, `0.4`: an imported profile's name need not say. */
        val nozzle: String? = null,
    ) {
        val volume: Triple<Float, Float, Float>?
            get() =
                if (maxX > minX && maxY > minY && height > 0f) {
                    Triple(maxX - minX, maxY - minY, height)
                } else {
                    null
                }
    }

    @Volatile
    private var cachedMetadata: Map<String, MachineMetadata>? = null

    /** The machines of [ImportedProfiles], which are no assets. */
    @Volatile
    var importedMachines: Map<String, MachineMetadata> = emptyMap()

    /** The filaments of [ImportedProfiles]. */
    @Volatile
    var importedFilaments: Set<String> = emptySet()

    private fun metadata(
        context: Context,
        profileName: String,
    ): MachineMetadata? = normalizeKey(profileName).let { importedMachines[it] ?: loadMetadata(context)[it] }

    /** The nozzle of an imported machine; the bundled ones have it in their name. */
    fun importedNozzleFor(profileName: String): String? = importedMachines[normalizeKey(profileName)]?.nozzle

    fun printVolumeFor(
        context: Context,
        profileName: String,
    ): Triple<Float, Float, Float>? {
        if (profileName.isBlank()) return null
        return metadata(context, profileName)?.volume
    }

    fun bedOriginFor(
        context: Context,
        profileName: String,
    ): Pair<Float, Float> =
        metadata(context, profileName)?.let { Pair(it.originX, it.originY) } ?: Pair(0f, 0f)

    fun extruderCountFor(
        context: Context,
        profileName: String,
    ): Int {
        if (profileName.isBlank()) return 1
        return metadata(context, profileName)?.extruderCount ?: 1
    }

    fun defaultProcessFor(
        context: Context,
        profileName: String,
    ): String? = metadata(context, profileName)?.defaultProcess

    /** [filaments] with the one to start with in front (many printers don't say what is loaded), then the user's own. */
    fun withDefaultFirst(
        context: Context,
        profileName: String,
        filaments: List<String>,
    ): List<String> = withDefaultFirst(metadata(context, profileName)?.defaultFilament, filaments, importedFilaments)

    internal fun withDefaultFirst(
        makerDefault: String?,
        filaments: List<String>,
        imported: Set<String> = emptySet(),
    ): List<String> {
        val first =
            makerDefault?.takeIf { it in filaments }
                ?: filaments.firstOrNull { it.startsWith("Generic PLA @") }
        return listOfNotNull(first) + (filaments - setOfNotNull(first)).sortedBy { it !in imported }
    }

    /** Null for several nozzles, for machines whose filament is changed by hand, and for Bambu's. */
    fun toolGcodeFor(
        context: Context,
        profileName: String,
    ): ToolGcode? = metadata(context, profileName)?.toolGcode

    private fun loadMetadata(context: Context): Map<String, MachineMetadata> {
        cachedMetadata?.let { return it }
        synchronized(this) {
            cachedMetadata?.let { return it }
            val loaded = parseFromAssets(context.assets)
            cachedMetadata = loaded
            return loaded
        }
    }

    private fun parseFromAssets(assets: AssetManager): Map<String, MachineMetadata> {
        val result = mutableMapOf<String, MachineMetadata>()
        val topEntries = runCatching { assets.list("profiles") }.getOrNull() ?: return result
        for (entry in topEntries) {
            if (entry.endsWith(".json", ignoreCase = true)) continue
            val machineRoot = "profiles/$entry/machine"
            val rawJsons = mutableMapOf<String, String>()
            collectJsonFiles(assets, machineRoot, rawJsons)
            if (rawJsons.isNotEmpty()) {
                result.putAll(parseVendorMachineJsons(rawJsons))
            }
        }
        return result
    }

    private fun collectJsonFiles(
        assets: AssetManager,
        dirPath: String,
        out: MutableMap<String, String>,
    ) {
        val children = runCatching { assets.list(dirPath) }.getOrNull() ?: return
        for (child in children) {
            val childPath = "$dirPath/$child"
            if (child.endsWith(".json", ignoreCase = true)) {
                runCatching {
                    assets.open(childPath).bufferedReader().use { it.readText() }
                }.getOrNull()?.let { text -> out[childPath] = text }
            } else {
                collectJsonFiles(assets, childPath, out)
            }
        }
    }

    /**
     * Pure-JVM parser for a single vendor's machine JSON files (keyed by path/filename -> raw JSON).
     * Resolves `inherits` chains within that vendor so child profiles inherit `printable_area`,
     * `printable_height`, `nozzle_diameter`, `single_extruder_multi_material`, and `support_mms`.
     */
    fun parseVendorMachineJsons(rawFiles: Map<String, String>): Map<String, MachineMetadata> {
        val byName = mutableMapOf<String, JSONObject>()
        for ((_, text) in rawFiles) {
            val obj = runCatching { JSONObject(text) }.getOrNull() ?: continue
            val name = obj.optString("name", "").trim()
            if (name.isNotEmpty()) {
                byName[name] = obj
            }
        }

        fun resolveOpt(
            name: String,
            key: String,
            depth: Int = 0,
        ): Any? {
            if (depth > 12) return null
            val obj = byName[name] ?: return null
            if (obj.has(key) && !obj.isNull(key)) return obj.get(key)
            val parent = obj.optString("inherits", "").trim()
            return if (parent.isNotEmpty()) resolveOpt(parent, key, depth + 1) else null
        }

        val out = mutableMapOf<String, MachineMetadata>()
        for ((name, obj) in byName) {
            var minX = Float.MAX_VALUE
            var minY = Float.MAX_VALUE
            var maxX = -Float.MAX_VALUE
            var maxY = -Float.MAX_VALUE

            // A list of corners, or all of them in one text.
            val corners =
                when (val area = resolveOpt(name, "printable_area")) {
                    is org.json.JSONArray -> (0 until area.length()).map { area.optString(it, "") }
                    is String -> area.split(",")
                    else -> emptyList()
                }
            for (corner in corners) {
                val parts = corner.split("x", "X")
                if (parts.size != 2) continue
                val x = parts[0].trim().toFloatOrNull() ?: continue
                val y = parts[1].trim().toFloatOrNull() ?: continue
                if (x < minX) minX = x
                if (x > maxX) maxX = x
                if (y < minY) minY = y
                if (y > maxY) maxY = y
            }
            val heightVal = resolveOpt(name, "printable_height")
            val height = heightVal?.toString()?.toFloatOrNull() ?: 0f

            val singleMulti =
                resolveOpt(name, "single_extruder_multi_material")?.toString()?.trim() == "1" ||
                    resolveOpt(name, "support_mms")?.toString()?.trim() == "1"
            val nozzles = resolveOpt(name, "nozzle_diameter") as? org.json.JSONArray
            val nozzleCount = nozzles?.length() ?: 1
            val extruders =
                when {
                    nozzleCount > 1 -> nozzleCount
                    singleMulti -> 4
                    else -> 1
                }

            // Bambu's machines `include` their G-code from template files, which isn't followed here.
            val loadsFilaments =
                obj.optString("instantiation") == "true" && resolveOpt(name, "include") == null && nozzleCount == 1 &&
                    resolveOpt(name, "manual_filament_change")?.toString()?.trim() != "1"
            val start = resolveOpt(name, "machine_start_gcode") as? String
            val change = (resolveOpt(name, "change_filament_gcode") ?: "") as? String

            val nozzleOffset =
                (resolveOpt(name, "extruder_offset") as? org.json.JSONArray)
                    ?.optString(0, "")
                    ?.split("x", "X")
                    ?.mapNotNull { it.trim().toFloatOrNull() }
                    ?.takeIf { it.size == 2 } ?: listOf(0f, 0f)

            val hasBounds = maxX > minX && maxY > minY && height > 0f
            out[normalizeKey(name)] =
                MachineMetadata(
                    minX = if (hasBounds) minX else 0f,
                    minY = if (hasBounds) minY else 0f,
                    maxX = if (hasBounds) maxX else 0f,
                    maxY = if (hasBounds) maxY else 0f,
                    height = if (hasBounds) height else 0f,
                    extruderCount = extruders,
                    toolGcode = if (loadsFilaments && start != null && change != null) ToolGcode(start, change) else null,
                    originX = if (hasBounds) minX - nozzleOffset[0] else 0f,
                    originY = if (hasBounds) minY - nozzleOffset[1] else 0f,
                    defaultProcess = resolveOpt(name, "default_print_profile") as? String,
                    defaultFilament = (resolveOpt(name, "default_filament_profile") as? org.json.JSONArray)?.optString(0),
                    nozzle = nozzles?.optString(0)?.takeIf { it.isNotBlank() },
                )
        }
        return out
    }

    private fun normalizeKey(name: String): String = name.trim().lowercase()
}
