package world.yemyat.slicepilot.repo

import android.content.SharedPreferences
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import world.yemyat.slicepilot.cloud.LanPrintManager.DiscoveredPrinter
import world.yemyat.slicepilot.cloud.PrinterProtocol

class SavedLanPrinterStoreTest {
    private val prefs = InMemoryPrefs()
    private val store = SavedLanPrinterStore(prefs)

    private val cc2 =
        DiscoveredPrinter(
            ip = "192.168.1.20",
            serial = "CC2-1",
            model = "Centauri Carbon 2",
            name = "Workshop",
            lanMode = true,
            needsAccessCode = true,
        )
    private val klipper =
        DiscoveredPrinter(
            ip = "192.168.1.30",
            serial = "moonraker:192.168.1.30:7125",
            model = "Klipper (Moonraker)",
            name = "voron",
            lanMode = true,
            protocol = PrinterProtocol.MOONRAKER,
            port = 7125,
        )

    @Test
    fun savedPrintersSurviveARestart() {
        store.save(cc2)
        store.save(klipper)
        assertEquals(listOf(klipper, cc2), SavedLanPrinterStore(prefs).printers)
    }

    @Test
    fun savingAgainUpdatesInPlace() {
        store.save(cc2)
        store.save(klipper)
        store.save(cc2.copy(ip = "192.168.1.99"))
        assertEquals(listOf(klipper, cc2.copy(ip = "192.168.1.99")), store.printers)
    }

    @Test
    fun removedPrinterStaysRemoved() {
        store.save(cc2)
        store.save(klipper)
        store.remove(cc2.id)
        assertEquals(listOf(klipper), SavedLanPrinterStore(prefs).printers)
    }

    @Test
    fun printersWithoutSerialAreToldApartByIp() {
        val a = cc2.copy(serial = "", ip = "192.168.1.40")
        val b = cc2.copy(serial = "", ip = "192.168.1.41")
        store.save(a)
        store.save(b)
        assertEquals(listOf(b, a), store.printers)
    }

    @Test
    fun scanUpdatesTheAddressAndKeepsPrintersThatDidNotAnswer() {
        store.save(cc2)
        store.save(klipper)
        val moved = cc2.copy(ip = "192.168.1.77")
        val stranger = cc2.copy(serial = "CC2-2", ip = "192.168.1.78")
        assertEquals(listOf(moved, stranger, klipper), store.mergeScan(listOf(moved, stranger)))
        assertEquals(listOf(klipper, moved), SavedLanPrinterStore(prefs).printers)
        assertFalse(store.contains(stranger.id))
    }

    @Test
    fun printerInCloudModeDoesNotOverwriteTheSavedOne() {
        store.save(cc2)
        val cloudMode = cc2.copy(lanMode = false)
        assertEquals(listOf(cloudMode), store.mergeScan(listOf(cloudMode)))
        assertEquals(listOf(cc2), SavedLanPrinterStore(prefs).printers)
    }

    @Test
    fun unreadableEntriesAreSkipped() {
        assertTrue(SavedLanPrinterStore.decode("{not-an-array").isEmpty())
        assertTrue(SavedLanPrinterStore.decode(null).isEmpty())
        val raw = SavedLanPrinterStore.encode(listOf(cc2, klipper)).replace("CC2_MQTT", "GONE")
        assertEquals(listOf(klipper), SavedLanPrinterStore.decode(raw))
    }

    private class InMemoryPrefs : SharedPreferences {
        private val data = linkedMapOf<String, Any?>()

        override fun getAll(): MutableMap<String, *> = data.toMutableMap()

        override fun getString(key: String?, defValue: String?): String? = (data[key] as? String) ?: defValue

        @Suppress("UNCHECKED_CAST")
        override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? =
            (data[key] as? MutableSet<String>) ?: defValues

        override fun getInt(key: String?, defValue: Int): Int = (data[key] as? Int) ?: defValue

        override fun getLong(key: String?, defValue: Long): Long = (data[key] as? Long) ?: defValue

        override fun getFloat(key: String?, defValue: Float): Float = (data[key] as? Float) ?: defValue

        override fun getBoolean(key: String?, defValue: Boolean): Boolean = (data[key] as? Boolean) ?: defValue

        override fun contains(key: String?): Boolean = data.containsKey(key)

        override fun edit(): SharedPreferences.Editor =
            object : SharedPreferences.Editor {
                private val pending = linkedMapOf<String, Any?>()
                private val removed = linkedSetOf<String>()
                private var cleared = false

                override fun putString(key: String?, value: String?) = apply { if (key != null) pending[key] = value }

                override fun putStringSet(key: String?, values: MutableSet<String>?) = apply { if (key != null) pending[key] = values }

                override fun putInt(key: String?, value: Int) = apply { if (key != null) pending[key] = value }

                override fun putLong(key: String?, value: Long) = apply { if (key != null) pending[key] = value }

                override fun putFloat(key: String?, value: Float) = apply { if (key != null) pending[key] = value }

                override fun putBoolean(key: String?, value: Boolean) = apply { if (key != null) pending[key] = value }

                override fun remove(key: String?) = apply { if (key != null) removed.add(key) }

                override fun clear() = apply { cleared = true }

                override fun commit(): Boolean {
                    apply()
                    return true
                }

                override fun apply() {
                    if (cleared) data.clear()
                    removed.forEach { data.remove(it) }
                    pending.forEach { (k, v) -> if (v == null) data.remove(k) else data[k] = v }
                }
            }

        override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) {}

        override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) {}
    }
}
