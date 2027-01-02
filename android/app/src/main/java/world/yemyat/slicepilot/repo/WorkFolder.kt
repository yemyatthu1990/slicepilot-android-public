package world.yemyat.slicepilot.repo

import android.content.Context
import world.yemyat.slicepilot.model.NextPlateStore
import java.io.File

/**
 * Where files are while the app works with them: models that come in or are on the plate, g-code being written.
 *
 * Android empties the cache when a phone runs low on space, also that of the app in use: models were gone within a
 * minute of being opened, and could not be sliced any more. It leaves this folder alone, so what is not needed any more
 * has to go ([letGo]). The cache can't take it: phones that came with Android 13 or newer count the two separately, and
 * refuse to rename a file from one to the other.
 */
class WorkFolder(
    val dir: File,
    private val cacheDir: File,
    private val hasSpaceToSpare: () -> Boolean = { dir.usableSpace > SPACE_TO_SPARE },
) {
    private val roots = listOf(dir, cacheDir).map { runCatching { it.canonicalFile }.getOrDefault(it) }

    /**
     * The file at [path]; null when it is gone. Up to 1.24.1 models were in the cache: one that still is moves here, or
     * is used from there when the phone refuses that.
     */
    fun open(path: String): File? {
        val place = placeOf(path) ?: return File(path).takeIf { it.isFile }
        val file = File(dir, place)
        if (file.isFile) return file
        val old = File(cacheDir, place).takeIf { it.isFile } ?: return null
        file.parentFile?.mkdirs()
        return if (old.renameTo(file)) file else old
    }

    /**
     * [file] in a folder of its own. Models come in under their own name, and the next "cube.stl" would take the place of
     * the one the slicer still has to read. One that is neither here nor in the cache stays where it is.
     */
    fun keep(file: File): File {
        val place = placeOf(file.path) ?: return file
        return if (place.startsWith("$KEPT/")) open(file.path) ?: file else takeOver(file)
    }

    /** Moves [file] to a folder of its own. None is used twice, so that a path never leads to another model. */
    fun takeOver(file: File): File {
        val now = System.currentTimeMillis()
        // A phone without any space left has no room for a folder either.
        val folder = (now..now + 99).asSequence().map { File(dir, "$KEPT/$it") }.firstOrNull { it.mkdirs() } ?: return file
        val kept = File(folder, file.name)
        return if (file.renameTo(kept)) kept else file
    }

    /**
     * Deletes the files at [paths], which are not in use any more. Those that are also in [wanted], the models that past
     * slices were cut from, stay as long as the phone has space to spare. Files from elsewhere always stay.
     */
    fun letGo(
        paths: Collection<String>,
        wanted: Collection<String>,
    ) {
        val stay = if (hasSpaceToSpare()) wanted.mapNotNull(::placeOf).toSet() else emptySet()
        for (place in paths.mapNotNull(::placeOf) - stay) {
            val file = File(dir, place)
            file.delete()
            if (place.startsWith("$KEPT/")) file.parentFile?.delete()
        }
    }

    /** Lets go of what an earlier run of the app left here, but for the files at [needed]. For [wanted] see [letGo]. */
    fun clearLeftovers(
        needed: Collection<String>,
        wanted: Collection<String>,
    ) {
        val stay = needed.mapNotNull(::placeOf).toSet()
        val (files, folders) = dir.walkBottomUp().filter { it != dir }.partition { it.isFile }
        letGo(files.map { it.path }.filter { placeOf(it) !in stay }, wanted)
        // Only those that are empty now.
        folders.forEach { it.delete() }
    }

    /** Where the file at [path] is in this folder, or in the cache. */
    private fun placeOf(path: String): String? {
        // The same folder has two names on Android, and a path can come with either.
        val file = runCatching { File(path).canonicalFile }.getOrNull() ?: return null
        return roots.firstOrNull { file != it && file.startsWith(it) }?.let { file.relativeTo(it).path }
    }

    companion object {
        private const val KEPT = "plate"
        private const val SPACE_TO_SPARE = 1L shl 30
        private var shared: WorkFolder? = null

        /** The one of this app. The first time it is asked for, it clears what the last run left. */
        @Synchronized
        fun of(context: Context): WorkFolder =
            shared ?: WorkFolder(File(context.noBackupFilesDir, "work"), context.cacheDir).also { work ->
                val prefs = context.getSharedPreferences("slicer_prefs", Context.MODE_PRIVATE)
                work.dir.mkdirs()
                work.clearLeftovers(
                    needed =
                        listOfNotNull(
                            prefs.getString("last_model_path", null),
                            prefs.getString("last_gcode_path", null),
                            NextPlateStore.restore(prefs)?.modelPath,
                        ),
                    wanted = GcodeHistoryStore(context).entries.value.mapNotNull { it.modelPath },
                )
                shared = work
            }
    }
}
