package world.yemyat.slicepilot.billing

import android.content.SharedPreferences
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ProEntitlementTest {
    private class InMemoryPrefs : SharedPreferences {
        private val map = LinkedHashMap<String, Any?>()

        override fun getAll(): MutableMap<String, *> = LinkedHashMap(map)

        override fun getString(key: String?, defValue: String?): String? = map[key] as? String ?: defValue

        @Suppress("UNCHECKED_CAST")
        override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? =
            map[key] as? MutableSet<String> ?: defValues

        override fun getInt(key: String?, defValue: Int): Int = map[key] as? Int ?: defValue

        override fun getLong(key: String?, defValue: Long): Long = map[key] as? Long ?: defValue

        override fun getFloat(key: String?, defValue: Float): Float = map[key] as? Float ?: defValue

        override fun getBoolean(key: String?, defValue: Boolean): Boolean = map[key] as? Boolean ?: defValue

        override fun contains(key: String?): Boolean = map.containsKey(key)

        override fun edit(): SharedPreferences.Editor =
            object : SharedPreferences.Editor {
                private val pending = LinkedHashMap<String, Any?>()
                private val removed = HashSet<String>()
                private var cleared = false

                override fun putString(key: String?, value: String?) = apply { if (key != null) pending[key] = value }

                override fun putStringSet(key: String?, values: MutableSet<String>?) =
                    apply { if (key != null) pending[key] = values }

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
                    if (cleared) map.clear()
                    removed.forEach { map.remove(it) }
                    map.putAll(pending)
                }
            }

        override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) {}

        override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) {}
    }

    @Test
    fun earlyAccessStartsLockedAndPersistsClaim() {
        val prefs = InMemoryPrefs()
        val mgr = EarlyAccessProEntitlementManager(prefs)

        assertFalse(mgr.state.value.isPro)
        assertFalse(mgr.state.value.isEarlyAccess)
        assertEquals(ProAccessMode.EARLY_ACCESS_FREE, mgr.state.value.mode)

        mgr.claimEarlyAccess(trigger = "slice_text", stampCount = 1)
        assertTrue(mgr.state.value.isPro)
        assertTrue(mgr.state.value.isEarlyAccess)

        // Fresh manager instance reading same prefs must restore unlocked state.
        val mgr2 = EarlyAccessProEntitlementManager(prefs)
        assertTrue(mgr2.state.value.isPro)
        assertTrue(mgr2.state.value.isEarlyAccess)

        // Reset restores free state cleanly.
        mgr2.resetEarlyAccess()
        assertFalse(mgr2.state.value.isPro)
        assertFalse(mgr2.state.value.isEarlyAccess)
    }
}
