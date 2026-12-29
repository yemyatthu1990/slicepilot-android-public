package world.yemyat.slicepilot.ui

import org.json.JSONArray
import org.json.JSONObject
import world.yemyat.slicepilot.cloud.FilamentInfo
import world.yemyat.slicepilot.cloud.LoadedTray

/** A spool entered by hand for one slot of a printer. */
data class ManualSpool(
    val trayId: Int,
    val material: String,
    val colorHex: String?,
    /** What the printer said about the slot at that moment; null when it said nothing. */
    val reported: String?,
)

/**
 * Spools entered by hand, laid over what the printer reports (tested without an Android context).
 *
 * The printer repeats its report all the time, so an entry holds until the printer says something
 * else about that slot than it did when the entry was made: then the spool was changed.
 */
object ManualSpools {
    private const val SLOTS = 4

    /** What the printer says about a slot, in a form two reports can be compared by. */
    private fun signature(tray: LoadedTray): String = "${tray.name}|${tray.type}|${tray.colorHex.orEmpty()}".uppercase()

    private fun applies(
        spool: ManualSpool,
        reported: List<LoadedTray>,
    ): Boolean {
        if (reported.isEmpty()) return true
        return reported.firstOrNull { it.trayId == spool.trayId }?.let(::signature) == spool.reported
    }

    /** [spools] with the one in [trayId] entered or replaced. */
    fun put(
        spools: List<ManualSpool>,
        reported: FilamentInfo?,
        trayId: Int,
        material: String,
        colorHex: String?,
    ): List<ManualSpool> {
        val said = reported?.trays.orEmpty().firstOrNull { it.trayId == trayId }?.let(::signature)
        return (spools.filterNot { it.trayId == trayId } + ManualSpool(trayId, material, colorHex, said)).sortedBy { it.trayId }
    }

    /** The printer's report with the entries that still hold. */
    fun merge(
        reported: FilamentInfo,
        spools: List<ManualSpool>,
    ): FilamentInfo {
        val valid = spools.filter { applies(it, reported.trays) }
        if (valid.isEmpty()) return reported
        val active = reported.trays.firstOrNull { it.name == reported.name && it.colorHex == reported.colorHex }
        val trays =
            valid.fold(reported.trays) { trays, spool ->
                val old = trays.firstOrNull { it.trayId == spool.trayId }
                val new = LoadedTray(spool.trayId, spool.material, spool.material, spool.colorHex, old?.canvasId ?: 0)
                if (old == null) trays + new else trays.map { if (it === old) new else it }
            }.sortedWith(compareBy({ it.canvasId }, { it.trayId }))
        val shown = trays.firstOrNull { it.trayId == active?.trayId && it.canvasId == active.canvasId } ?: trays.first()
        return reported.copy(present = true, name = shown.name, colorHex = shown.colorHex, trays = trays)
    }

    /**
     * The slots a spool can be entered for: those the printer reports, and all four when it reports
     * none or leaves out the ones it knows nothing about, as the Snapmaker U1 does.
     */
    fun slots(
        reported: List<LoadedTray>,
        shown: List<LoadedTray>,
        reportsKnownOnly: Boolean,
    ): List<Int> {
        val all = if (reported.isEmpty() || reportsKnownOnly) (0 until SLOTS).toList() else emptyList()
        return (all + (reported + shown).map { it.trayId }).distinct().sorted()
    }

    /**
     * Versions up to 1.23.0 kept a spool entered by hand as if the printer had reported it, and only
     * one. Returns it, or null when [cached] is a real report.
     */
    fun fromOldCache(cached: FilamentInfo): ManualSpool? {
        val tray = cached.trays.singleOrNull() ?: return null
        if (tray.name.isBlank() || tray.name != tray.type || tray.canvasId != 0) return null
        return ManualSpool(tray.trayId, tray.type, tray.colorHex, reported = null)
    }

    fun toJson(spools: List<ManualSpool>): String =
        JSONArray(
            spools.map {
                JSONObject()
                    .put("tray", it.trayId)
                    .put("material", it.material)
                    .put("color", it.colorHex ?: JSONObject.NULL)
                    .put("reported", it.reported ?: JSONObject.NULL)
            },
        ).toString()

    fun fromJson(text: String?): List<ManualSpool> =
        try {
            val array = JSONArray(text.orEmpty().ifBlank { "[]" })
            (0 until array.length()).map { i ->
                val o = array.getJSONObject(i)
                ManualSpool(
                    trayId = o.getInt("tray"),
                    material = o.getString("material"),
                    colorHex = if (o.isNull("color")) null else o.getString("color"),
                    reported = if (o.isNull("reported")) null else o.getString("reported"),
                )
            }
        } catch (_: Exception) {
            emptyList()
        }
}
