package world.yemyat.slicepilot.repo

import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import java.io.File
import java.io.IOException
import java.util.zip.ZipException
import java.util.zip.ZipFile

/** Separates a download's own reference from the file picked out of the ZIP it turned out to be. */
private const val IN_ZIP = "#in-zip/"

/** The download [url] stands for, and which file of its ZIP, if one was picked. */
internal fun splitZipRef(url: String): Pair<String, String?> {
    val at = url.indexOf(IN_ZIP)
    return if (at < 0) url to null else url.substring(0, at) to url.substring(at + IN_ZIP.length)
}

private fun isZip(file: File): Boolean = file.inputStream().use { it.read() == 'P'.code && it.read() == 'K'.code }

private fun unreadable() = IOException(AppStrings.get(R.string.cl_file_no_model))

private fun <T> readZip(
    archive: File,
    block: (ZipFile) -> T,
): T =
    try {
        ZipFile(archive).use(block)
    } catch (e: ZipException) {
        android.util.Log.w("ModelBrowser", "unreadable zip ${archive.name}", e)
        throw unreadable()
    }

/**
 * The models inside a downloaded ZIP, each as a file of [origin] to pick, or null when [archive] is a
 * model itself. What a site calls "x.stl" can be a ZIP, so only the content counts.
 */
internal fun modelsInZip(
    archive: File,
    origin: ModelFile,
): List<ModelFile>? {
    if (!isZip(archive)) {
        if (!looksLikeStl(archive)) throw unreadable()
        return null
    }
    return readZip(archive) { zip ->
        val entries = zip.entries().asSequence().filter { !it.isDirectory && !it.name.contains("__MACOSX") }.toList()
        // A 3MF is a ZIP too, with its mesh in a .model part.
        if (entries.any { it.name.endsWith(".model", ignoreCase = true) }) return@readZip null
        val models =
            entries.filter {
                val base = it.name.substringAfterLast('/')
                !base.startsWith("._") && (base.endsWith(".stl", ignoreCase = true) || base.endsWith(".3mf", ignoreCase = true))
            }
        if (models.isEmpty()) throw IOException(AppStrings.get(R.string.cl_zip_without_model))
        val names = models.groupingBy { it.name.substringAfterLast('/') }.eachCount()
        models.map {
            val base = it.name.substringAfterLast('/')
            ModelFile(
                name = if (names[base] == 1) base else it.name,
                url = splitZipRef(origin.url).first + IN_ZIP + it.name,
                sizeBytes = it.size.takeIf { size -> size >= 0 },
            )
        }
    }
}

/** Unpacks the file [entryName] of [archive] next to it, as [name]. */
internal fun extractZipEntry(
    archive: File,
    entryName: String,
    name: String,
): File =
    readZip(archive) { zip ->
        val entry = zip.getEntry(entryName) ?: throw IOException(AppStrings.get(R.string.cl_zip_without_model))
        val out = File(archive.parentFile, name.replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1F]"), "_"))
        zip.getInputStream(entry).use { input -> out.outputStream().use { input.copyTo(it) } }
        out
    }

/** False for what is certainly no STL, e.g. a photo uploaded as "x.stl". */
internal fun looksLikeStl(file: File): Boolean {
    val head = file.inputStream().use { input ->
        val buf = ByteArray(64 * 1024)
        var n = 0
        while (n < buf.size) {
            val r = input.read(buf, n, buf.size - n)
            if (r < 0) break
            n += r
        }
        buf.copyOf(n)
    }
    if (head.size >= 84) {
        val triangles = java.nio.ByteBuffer.wrap(head, 80, 4).order(java.nio.ByteOrder.LITTLE_ENDIAN).int.toLong() and 0xFFFFFFFFL
        if (triangles > 0 && file.length() >= 84 + 50 * triangles) return true
    }
    val text = String(head, Charsets.ISO_8859_1).lowercase()
    return text.trimStart().startsWith("solid") || text.contains("facet")
}
