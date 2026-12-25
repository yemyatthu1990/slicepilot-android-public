package world.yemyat.slicepilot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class BundledProfilesTest {
    @get:Rule
    val folder = TemporaryFolder()

    private lateinit var resources: File
    private lateinit var system: File
    private val profiles get() = File(resources, "profiles")

    @Before
    fun setUp() {
        resources = folder.newFolder("resources")
        system = File(folder.newFolder("app_slic3r"), "system")
    }

    private fun bundled(version: String) = BundledProfiles(resources, system, version)

    /** What a version ships: its vendor file holds [content]. */
    private fun ship(content: String): (File) -> Unit = { File(it, "BBL.json").writeText(content) }

    private fun assertBothHold(content: String) {
        assertEquals(content, File(profiles, "BBL.json").readText())
        assertEquals(content, File(system, "BBL.json").readText())
    }

    @Test
    fun unzipTakesOnlyTheProfiles() {
        val apk = folder.newFile("base.apk")
        ZipOutputStream(apk.outputStream()).use { zip ->
            for (name in listOf(
                "classes.dex",
                "assets/profiles/BBL.json",
                "assets/fonts/a.ttf",
                "assets/profiles/BBL/machine/A1.json",
            )) {
                zip.putNextEntry(ZipEntry(name))
                zip.write(name.toByteArray())
            }
        }
        val dest = folder.newFolder("dest")

        assertEquals(2, BundledProfiles.unzip(apk, "assets/profiles/", dest))

        val files = dest.walk().filter { it.isFile }.associate { it.relativeTo(dest).invariantSeparatorsPath to it.readText() }
        assertEquals(
            mapOf(
                "BBL.json" to "assets/profiles/BBL.json",
                "BBL/machine/A1.json" to "assets/profiles/BBL/machine/A1.json",
            ),
            files,
        )
    }

    @Test
    fun unpacksOncePerVersion() {
        bundled("94").install(ship("one"))
        assertBothHold("one")
        bundled("94").install { fail("unpacked again") }
        assertBothHold("one")
    }

    @Test
    fun aNewVersionLeavesNothingBehind() {
        bundled("94").install(ship("one"))
        File(system, "BBL.opc").writeText("parsed from one")

        val next = bundled("95")
        next.install(ship("two"))
        next.deleteOld()

        assertBothHold("two")
        assertFalse(File(system, "BBL.opc").exists())
        assertEquals(listOf("profiles"), resources.list()?.toList())
    }

    @Test
    fun replacesTheTwoCopiesOfOlderAppVersions() {
        for (copy in listOf(profiles, system)) {
            copy.mkdirs()
            ship("one")(copy)
            File(copy, ".presets-version").writeText("94-multi-vendor-v1")
        }

        val next = bundled("95")
        next.install(ship("two"))
        next.deleteOld()

        assertTrue(Files.isSymbolicLink(system.toPath()))
        assertBothHold("two")
        assertEquals(listOf("profiles"), resources.list()?.toList())
    }

    @Test
    fun keepsTheOldProfilesWhenTheDiskIsFull() {
        bundled("94").install(ship("one"))

        assertThrows(IOException::class.java) {
            bundled("95").install {
                ship("two")(it)
                throw IOException("No space left on device")
            }
        }
        assertBothHold("one")
        assertEquals(listOf("profiles"), resources.list()?.toList())

        bundled("95").install(ship("two"))
        assertBothHold("two")
    }

    @Test
    fun copiesWhereLinksDoNotWork() {
        for (version in listOf("94", "95")) {
            BundledProfiles(resources, system, version) { _, _ -> throw IOException("no links") }.install(ship(version))
            assertBothHold(version)
            assertFalse(Files.isSymbolicLink(system.toPath()))
        }
    }
}
