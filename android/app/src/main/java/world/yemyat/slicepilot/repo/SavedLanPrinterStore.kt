package world.yemyat.slicepilot.repo

import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject
import world.yemyat.slicepilot.cloud.LanPrintManager.DiscoveredPrinter
import world.yemyat.slicepilot.cloud.PrinterProtocol

/**
 * LAN printers the user has connected to, most recently added first, so they can be picked again
 * without a scan or retyping the address. Access codes are not in here: they stay encrypted in
 * `SecureTokenStore`, keyed by printer.
 */
class SavedLanPrinterStore(
    private val prefs: SharedPreferences,
) {
    var printers: List<DiscoveredPrinter> = decode(prefs.getString(PREFS_KEY, null))
        private set

    fun contains(id: String): Boolean = printers.any { it.id == id }

    /** Adds [printer], or updates its details in place when it is already saved. */
    fun save(printer: DiscoveredPrinter) {
        if (printer.id.isBlank() || !printer.lanMode) return
        val updated =
            if (contains(printer.id)) {
                printers.map { if (it.id == printer.id) printer else it }
            } else {
                listOf(printer) + printers
            }
        if (updated != printers) persist(updated)
    }

    fun remove(id: String) {
        if (contains(id)) persist(printers.filterNot { it.id == id })
    }

    /**
     * Combines a scan result with the saved printers: a saved printer that answered gets its new
     * details (its IP may have changed), one that did not answer stays in the list.
     */
    fun mergeScan(found: List<DiscoveredPrinter>): List<DiscoveredPrinter> {
        found.filter { contains(it.id) }.forEach(::save)
        val foundIds = found.map { it.id }.toSet()
        return found + printers.filterNot { it.id in foundIds }
    }

    private fun persist(updated: List<DiscoveredPrinter>) {
        printers = updated
        prefs.edit().putString(PREFS_KEY, encode(updated)).apply()
    }

    companion object {
        const val PREFS_KEY = "saved_lan_printers_v1"

        fun encode(list: List<DiscoveredPrinter>): String {
            val arr = JSONArray()
            for (p in list) {
                arr.put(
                    JSONObject()
                        .put("ip", p.ip)
                        .put("serial", p.serial)
                        .put("model", p.model)
                        .put("name", p.name)
                        .put("needsAccessCode", p.needsAccessCode)
                        .put("protocol", p.protocol.name)
                        .put("port", p.port),
                )
            }
            return arr.toString()
        }

        /** Entries that cannot be read (unknown protocol, no address) are skipped. */
        fun decode(raw: String?): List<DiscoveredPrinter> {
            if (raw.isNullOrBlank()) return emptyList()
            val arr = runCatching { JSONArray(raw) }.getOrNull() ?: return emptyList()
            return (0 until arr.length())
                .mapNotNull { i ->
                    val o = arr.optJSONObject(i) ?: return@mapNotNull null
                    val protocol =
                        PrinterProtocol.entries.firstOrNull { it.name == o.optString("protocol") }
                            ?: return@mapNotNull null
                    DiscoveredPrinter(
                        ip = o.optString("ip"),
                        serial = o.optString("serial"),
                        model = o.optString("model"),
                        name = o.optString("name"),
                        lanMode = true,
                        needsAccessCode = o.optBoolean("needsAccessCode"),
                        protocol = protocol,
                        port = o.optInt("port", protocol.defaultPort),
                    ).takeIf { it.id.isNotBlank() }
                }.distinctBy { it.id }
        }
    }
}
