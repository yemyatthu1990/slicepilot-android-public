package world.yemyat.slicepilot.model

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/** The OrcaSlicer profiles the user added, next to the ones the app comes with. */
data class ImportedProfiles(
    val items: List<Item> = emptyList(),
    /** Bed and tools of each imported printer, as `BundledProfileCatalog` reads them. */
    val machines: Map<String, BundledProfileCatalog.MachineMetadata> = emptyMap(),
) {
    enum class Kind(val key: String) {
        PRINTER("printer"),
        FILAMENT("filament"),
        PROCESS("process"),
        ;

        companion object {
            fun of(key: String): Kind? = entries.firstOrNull { it.key == key }
        }
    }

    data class Item(
        val kind: Kind,
        val name: String,
    )

    enum class Reason {
        BUILT_IN,
        MISSING_PARENT,
        UNSUPPORTED,
        UNREADABLE,
    }

    data class Skipped(
        val name: String,
        val reason: Reason,
        /** For [Reason.MISSING_PARENT], the profile this one builds on. */
        val parent: String = "",
    )

    data class ImportResult(
        val imported: List<Item>,
        val skipped: List<Skipped>,
    )

    companion object {
        /** Reads `NativeLib.nativeGetImportedPresets()`. */
        fun parse(json: String): ImportedProfiles {
            val root = objectOrEmpty(json)
            val items =
                Kind.entries.flatMap { kind ->
                    val names = root.optJSONArray(kind.key) ?: JSONArray()
                    (0 until names.length()).map { Item(kind, names.getString(it)) }.sortedBy { it.name.lowercase() }
                }
            val machines = root.optJSONArray("machines") ?: JSONArray()
            return ImportedProfiles(
                items = items,
                machines =
                    BundledProfileCatalog.parseVendorMachineJsons(
                        (0 until machines.length()).associate { it.toString() to machines.getJSONObject(it).toString() },
                    ),
            )
        }

        /** Reads what `NativeLib.nativeImportPresets()` answered. */
        fun parseResult(json: String): ImportResult {
            val root = objectOrEmpty(json)
            val imported = root.optJSONArray("imported") ?: JSONArray()
            val skipped = root.optJSONArray("skipped") ?: JSONArray()
            return ImportResult(
                imported =
                    (0 until imported.length()).mapNotNull {
                        val item = imported.getJSONObject(it)
                        Kind.of(item.optString("type"))?.let { kind -> Item(kind, item.optString("name")) }
                    },
                skipped =
                    (0 until skipped.length()).map {
                        val item = skipped.getJSONObject(it)
                        Skipped(
                            name = item.optString("name"),
                            reason =
                                when (item.optString("reason")) {
                                    "builtin" -> Reason.BUILT_IN
                                    "missing_parent" -> Reason.MISSING_PARENT
                                    "unsupported" -> Reason.UNSUPPORTED
                                    else -> Reason.UNREADABLE
                                },
                            parent = item.optString("detail"),
                        )
                    },
            )
        }

        private fun objectOrEmpty(json: String): JSONObject =
            try {
                JSONObject(json)
            } catch (_: JSONException) {
                JSONObject()
            }
    }
}
