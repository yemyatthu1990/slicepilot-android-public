package world.yemyat.slicepilot.repo

import android.content.ContextWrapper
import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class GcodeHistoryStoreTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private val spools = listOf(FileSpool(0, 0, 0, "PLA", "#E53935"), FileSpool(1, 1, 2))

    private val filesDir by lazy { tmp.newFolder("files") }
    private val manifest get() = File(filesDir, "gcodes/history.json")

    /** The store as it is after an app start. */
    private fun store() =
        GcodeHistoryStore(
            object : ContextWrapper(null) {
                override fun getFilesDir(): File = this@GcodeHistoryStoreTest.filesDir
            },
        )

    private fun slice(name: String = "part"): File = File(tmp.newFolder(), "$name.gcode").apply { writeText("G1 X1\n") }

    @Test
    fun `the spools stay with the file after a restart`() {
        val path = store().record(slice(), "/models/part.3mf", "Printer", spools)
        assertEquals(spools, store().spoolsOf(path))
    }

    @Test
    fun `every file has its own spools`() {
        val store = store()
        val first = store.record(slice("a"), null, null, spools)
        val second = store.record(slice("b"), null, null)
        assertEquals(spools, store.spoolsOf(first))
        assertEquals(emptyList<FileSpool>(), store.spoolsOf(second))
        assertEquals(emptyList<FileSpool>(), store.spoolsOf(null))
    }

    @Test
    fun `other spools replace the ones of that file only`() {
        val store = store()
        val first = checkNotNull(store.record(slice("a"), null, null, spools))
        val second = store.record(slice("b"), null, null, spools)
        val picked = listOf(FileSpool(0, 0, 3, "PETG", "#212121"), spools[1])
        store.setSpools(first, picked)
        store.setSpools("/not/filed.gcode", picked)
        val restarted = store()
        assertEquals(picked, restarted.spoolsOf(first))
        assertEquals(spools, restarted.spoolsOf(second))
        assertEquals(2, restarted.entries.value.size)
    }

    @Test
    fun `opening a file from Files keeps its spools`() {
        val path = checkNotNull(store().record(slice(), null, null, spools))
        val restarted = store()
        assertEquals(path, restarted.record(File(path), null, null))
        assertEquals(spools, restarted.spoolsOf(path))
    }

    @Test
    fun `a list from before the spools were kept still opens`() {
        val path = store().record(slice(), null, "Printer", spools)
        val old = JSONArray(manifest.readText())
        old.getJSONObject(0).remove("spools")
        manifest.writeText(old.toString())
        val restarted = store()
        assertEquals(listOf(path), restarted.entries.value.map { it.gcodePath })
        assertEquals("Printer", restarted.entries.value.single().printer)
        assertEquals(emptyList<FileSpool>(), restarted.spoolsOf(path))
    }

    @Test
    fun `the spools use the names of a print's slot map`() {
        store().record(slice(), null, null, spools)
        val saved = JSONArray(manifest.readText()).getJSONObject(0).getJSONArray("spools")
        assertEquals(2, saved.length())
        with(saved.getJSONObject(1)) {
            assertEquals(1, getInt("t"))
            assertEquals(1, getInt("canvas_id"))
            assertEquals(2, getInt("tray_id"))
            assertEquals("", getString("type"))
            assertEquals("", getString("color"))
        }
    }

    @Test
    fun `a slice moves into the archive`() {
        val gcode = slice()
        val store = store()
        val path = checkNotNull(store.record(gcode, null, null, spools))
        assertTrue(store.owns(path))
        assertTrue(File(path).exists())
        assertFalse(gcode.exists())
    }
}
