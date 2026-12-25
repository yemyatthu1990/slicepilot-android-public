package world.yemyat.slicepilot

import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.zip.ZipFile

/**
 * The printer, filament and process profiles that ship in the APK: over 5,000 small files the engine
 * reads from disk, unpacked once per installed version ([version]).
 *
 * The engine looks for them in `<resources>/profiles` and in [system], so the second is a link to the
 * first. A new version replaces the whole folder: the engine saves its parsed copies (`.opc`) next to the
 * profiles and would go on using those, because a changed profile doesn't always raise its vendor's version.
 */
internal class BundledProfiles(
    private val resources: File,
    private val system: File,
    private val version: String,
    private val link: (File, File) -> Unit = { at, target -> Files.createSymbolicLink(at.toPath(), target.toPath()) },
) {
    private val profiles = File(resources, "profiles")

    /**
     * Makes both folders hold this version's profiles; [unpack] fills the folder it is given. When it
     * fails (a full disk), the profiles of the version before stay in place.
     */
    fun install(unpack: (File) -> Unit) {
        if (!holdsThisVersion(profiles)) {
            val fresh = File(resources, "profiles.new")
            fresh.deleteRecursively()
            fresh.mkdirs()
            try {
                unpack(fresh)
                File(fresh, STAMP).writeText(version)
            } catch (e: Exception) {
                fresh.deleteRecursively()
                throw e
            }
            putAside(profiles)
            if (!fresh.renameTo(profiles)) throw IOException("Can't move the new profiles into place")
        }
        if (!holdsThisVersion(system)) {
            putAside(system)
            try {
                link(system, profiles)
            } catch (e: Exception) {
                // No links here: then the engine needs a second copy.
                profiles.copyRecursively(system, overwrite = true)
            }
        }
    }

    /** Deletes what [install] put aside: thousands of files, so not while someone waits for the app. */
    fun deleteOld() {
        resources.listFiles { file -> file.name.startsWith(OLD) }?.forEach { it.deleteRecursively() }
    }

    private fun holdsThisVersion(folder: File): Boolean =
        runCatching { File(folder, STAMP).readText() }.getOrNull() == version

    private fun putAside(folder: File) {
        val path = folder.toPath()
        if (Files.isSymbolicLink(path)) {
            // Never deleteRecursively(): that would follow the link and empty the folder behind it.
            Files.delete(path)
        } else if (folder.exists() && !folder.renameTo(File(resources, OLD + System.nanoTime()))) {
            folder.deleteRecursively()
        }
    }

    companion object {
        private const val STAMP = ".presets-version"
        private const val OLD = "old-"

        /**
         * Unpacks all files below [prefix] in [apk] into [dest] and returns how many there were. One pass
         * over the archive: AssetManager would search it from the start again for every folder it lists.
         */
        fun unzip(apk: File, prefix: String, dest: File): Int {
            var count = 0
            ZipFile(apk).use { zip ->
                for (entry in zip.entries()) {
                    if (entry.isDirectory || !entry.name.startsWith(prefix)) continue
                    val file = File(dest, entry.name.removePrefix(prefix))
                    file.parentFile?.mkdirs()
                    zip.getInputStream(entry).use { input -> file.outputStream().use { input.copyTo(it) } }
                    count++
                }
            }
            return count
        }
    }
}
