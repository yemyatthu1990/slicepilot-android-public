package world.yemyat.slicepilot.repo

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class ModelZipTest {
    @get:Rule val tmp = TemporaryFolder()

    private val listed = ModelFile(name = "Desk Dock.stl", url = "printpal://file/u1", sizeBytes = null)

    private fun zip(vararg entries: Pair<String, String>): File {
        val f = tmp.newFile("Desk Dock.stl")
        ZipOutputStream(f.outputStream()).use { z ->
            entries.forEach { (n, body) ->
                z.putNextEntry(ZipEntry(n))
                z.write(body.toByteArray())
                z.closeEntry()
            }
        }
        return f
    }

    @Test
    fun aZipNamedStlListsItsModels() {
        val f = zip("v2_base.stl" to "solid base", "readme.txt" to "x", "source.zip" to "x", "plate.3mf" to "abc", "__MACOSX/._v2_base.stl" to "x")
        val models = modelsInZip(f, listed)!!
        assertEquals(listOf("v2_base.stl", "plate.3mf"), models.map { it.name })
        assertEquals("printpal://file/u1" to "v2_base.stl", splitZipRef(models[0].url))
        assertEquals("printpal", modelProviderIdFor(models[0].url))
        val out = extractZipEntry(f, "v2_base.stl", models[0].name)
        assertEquals("v2_base.stl", out.name)
        assertEquals("solid base", out.readText())
    }

    @Test
    fun sameNamesInTwoFoldersStayApart() {
        val f = zip("small/box.stl" to "1", "../big/box.stl" to "2")
        val models = modelsInZip(f, listed)!!
        assertEquals(listOf("small/box.stl", "../big/box.stl"), models.map { it.name })
        val out = extractZipEntry(f, splitZipRef(models[1].url).second!!, models[1].name)
        assertEquals("2", out.readText())
        assertEquals(tmp.root.canonicalPath, out.canonicalFile.parent)
    }

    @Test
    fun a3mfIsNotUnpacked() {
        assertNull(modelsInZip(zip("3D/3dmodel.model" to "<model/>", "Metadata/x.stl" to "1"), listed))
    }

    @Test
    fun zipWithoutModelIsAnError() {
        assertTrue(runCatching { modelsInZip(zip("kat.jpeg" to "x"), listed) }.isFailure)
    }

    @Test
    fun onlyRealStlsPass() {
        fun file(bytes: ByteArray) = tmp.newFile().apply { writeBytes(bytes) }
        val one = ByteBuffer.allocate(134).order(ByteOrder.LITTLE_ENDIAN).putInt(80, 1).array()
        assertTrue(looksLikeStl(file(one)))
        assertFalse(looksLikeStl(file(one.copyOf(100))))
        assertTrue(looksLikeStl(file("solid OpenSCAD_Model\n facet normal 0 0 1".toByteArray())))
        val photo = ByteArray(5000) { (it * 7).toByte() }.also { byteArrayOf(-1, -40, -1, -31).copyInto(it) }
        assertFalse(looksLikeStl(file(photo)))
        assertTrue(runCatching { modelsInZip(file(photo), listed) }.isFailure)
        assertNull(modelsInZip(file(one), listed))
    }
}
