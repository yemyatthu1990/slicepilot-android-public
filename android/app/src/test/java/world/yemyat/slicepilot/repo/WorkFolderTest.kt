package world.yemyat.slicepilot.repo

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files

class WorkFolderTest {
    @get:Rule val tmp = TemporaryFolder()

    private lateinit var cache: File
    private lateinit var work: WorkFolder
    private var spaceToSpare = true

    @Before
    fun setUp() {
        cache = tmp.newFolder("cache")
        work = WorkFolder(tmp.newFolder("no_backup", "work"), cache) { spaceToSpare }
    }

    private fun file(
        folder: File,
        path: String,
        text: String = path,
    ) = File(folder, path).apply {
        parentFile!!.mkdirs()
        writeText(text)
    }

    /** What Android does on a phone that runs out of space. */
    private fun emptyCache() = cache.listFiles()!!.forEach { it.deleteRecursively() }

    @Test
    fun anOpenedModelOutlivesTheCache() {
        val model = work.keep(file(work.dir, "downloads/cube.stl"))
        emptyCache()
        assertEquals("downloads/cube.stl", model.readText())
        assertEquals(model, work.open(model.path))
    }

    @Test
    fun modelsOfTheSameNameDoNotReplaceEachOther() {
        val first = work.keep(file(work.dir, "downloads/cube.stl", "first"))
        val second = work.keep(file(work.dir, "downloads/cube.stl", "second"))
        assertNotEquals(first, second)
        assertEquals(listOf("first", "second"), listOf(first, second).map { it.readText() })
        assertEquals("it stays where it is", first, work.keep(first))
    }

    @Test
    fun onlyAModelThatWasSlicedStays() {
        val sliced = work.keep(file(work.dir, "picked/0/cube.stl"))
        val other = work.keep(file(work.dir, "picked/0/other.stl"))
        work.letGo(listOf(sliced.path, other.path), wanted = listOf(sliced.path))
        assertEquals(sliced, work.open(sliced.path))
        assertNull(work.open(other.path))
        assertFalse("its folder goes with it", other.parentFile!!.exists())
    }

    @Test
    fun nothingStaysOnANearlyFullPhone() {
        val sliced = work.keep(file(work.dir, "picked/0/cube.stl"))
        spaceToSpare = false
        work.letGo(listOf(sliced.path), wanted = listOf(sliced.path))
        assertNull(work.open(sliced.path))
    }

    @Test
    fun aModelOfAnOlderVersionIsTakenOutOfTheCache() {
        val old = file(cache, "plate/0/cube.stl", "old")
        val model = work.keep(old)
        emptyCache()
        assertEquals("old", model.readText())
        // The path its slice knows it by still leads to it.
        assertEquals(model, work.open(old.path))
        work.letGo(listOf(model.path), wanted = listOf(old.path))
        assertTrue(model.exists())
    }

    /** Phones that came with Android 13 or newer refuse to rename a file from the cache, like two file systems do. */
    @Test
    fun aModelThatCannotLeaveTheCacheIsUsedFromThere() {
        val memory = File("/dev/shm").toPath()
        assumeTrue(Files.isWritable(memory) && Files.getFileStore(memory) != Files.getFileStore(work.dir.toPath()))
        val cache = Files.createTempDirectory(memory, "cache").toFile()
        try {
            val work = WorkFolder(work.dir, cache) { true }
            val old = file(cache, "plate/0/cube.stl", "old")
            assertFalse(old.renameTo(File(work.dir, "cube.stl")))
            assertEquals(old, work.keep(old))
            assertEquals(old, work.open(old.path))
            work.letGo(listOf(old.path), wanted = emptyList())
            assertEquals("old", old.readText())
        } finally {
            cache.deleteRecursively()
        }
    }

    @Test
    fun withoutAnySpaceAModelStaysWhereItCameIn() {
        // No folder can be made in a file, as little as on a full phone.
        file(work.dir, "plate")
        val model = file(work.dir, "downloads/cube.stl")
        assertEquals(model, work.keep(model))
        assertTrue(model.exists())
    }

    @Test
    fun filesFromElsewhereStayWhereTheyAre() {
        // A name that starts like the cache's.
        for (folder in listOf("favorites", "cache2")) {
            val own = file(tmp.root, "$folder/cube.stl")
            assertEquals(own, work.keep(own))
            assertEquals(own, work.open(own.path))
            work.letGo(listOf(own.path), wanted = emptyList())
            assertTrue(own.exists())
        }
        val own = File(tmp.root, "favorites/cube.stl")
        val taken = work.takeOver(own)
        assertFalse(own.exists())
        assertTrue(taken.startsWith(work.dir))
        assertNull(work.open(own.path))
    }

    @Test
    fun aNewRunKeepsOnlyWhatIsNeeded() {
        val needed = work.keep(file(work.dir, "downloads/needed.3mf"))
        val sliced = work.keep(file(work.dir, "downloads/sliced.stl"))
        val other = work.keep(file(work.dir, "downloads/other.stl"))
        file(work.dir, "downloads/site-models.zip")
        file(work.dir, "half.gcode")
        val elsewhere = File(tmp.root, "favorites/cube.stl").path

        work.clearLeftovers(listOf(needed.path, elsewhere), wanted = listOf(sliced.path, elsewhere))
        assertEquals(setOf(needed, sliced), work.dir.walk().filter { it.isFile }.toSet())
        assertFalse("no empty folders", other.parentFile!!.exists() || File(work.dir, "downloads").exists())

        spaceToSpare = false
        work.clearLeftovers(listOf(needed.path), wanted = listOf(needed.path, sliced.path))
        assertEquals(listOf(needed), work.dir.walk().filter { it.isFile }.toList())
    }

    /** Android calls the same folder /data/data/… and /data/user/0/…, and a notification brings back the other name. */
    @Test
    fun bothNamesOfTheFolderLeadToTheFile() {
        val otherName = File(tmp.root.parentFile, "${tmp.root.name}-link")
        Files.createSymbolicLink(otherName.toPath(), tmp.root.toPath())
        try {
            val model = work.keep(file(work.dir, "downloads/cube.stl"))
            val path = File(otherName, model.relativeTo(tmp.root).path).path
            assertEquals(model, work.open(path))
            work.letGo(listOf(model.path), wanted = listOf(path))
            assertTrue(model.exists())
            work.letGo(listOf(path), wanted = emptyList())
            assertFalse(model.exists())
        } finally {
            otherName.delete()
        }
    }
}
