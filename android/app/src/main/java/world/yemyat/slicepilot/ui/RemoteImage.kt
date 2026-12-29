package world.yemyat.slicepilot.ui

import android.content.Context
import android.graphics.ImageDecoder
import android.util.Log
import android.util.LruCache
import androidx.annotation.MainThread
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

private const val IMAGE_LOG_TAG = "RemoteImage"

/** A model's photo as a tile: a card, the strip under the carousel, the overview of all photos. */
internal const val PHOTO_TILE = 512

/** A model's photo across a phone's screen. */
internal const val PHOTO_PAGE = 1600

/** The same across a tablet's. */
internal const val PHOTO_WIDE = 2048

/** Zoomed in. Nothing is decoded bigger, which also keeps it far below Android's 100 MB Canvas limit. */
internal const val PHOTO_DETAIL = 3072

/** Every size the app asks for, so that a copy already here can stand in for another one. */
private val SIZES = intArrayOf(96, 192, PHOTO_TILE, 720, PHOTO_PAGE, PHOTO_WIDE, PHOTO_DETAIL)

/** A photo of a model or in a comment, or somebody's profile picture. */
private val PRINTABLES_PHOTO =
    Regex("""(https://media\.printables\.com/media/(?:prints|comment_images|auth)(?:/.+)?)/([^/]+)\.(\w+)""")

/**
 * The address of [url] at about [maxDim] px along its longest edge, for the sites that resize. Their
 * originals run to 7 MB a photo, and one model can have forty. Other addresses are returned as they are.
 */
internal fun sizedUrl(
    url: String,
    maxDim: Int,
): String {
    val size = maxDim.coerceIn(64, PHOTO_DETAIL)
    val box = (if ('?' in url) "&" else "?") + "x-oss-process=image/resize,m_lfit,w_$size,h_$size"
    return when {
        // A copy already.
        "x-oss-process=" in url || "/thumbs/" in url -> {
            url
        }

        // MakerWorld. It answers in WebP by itself; asked for WebP, it sends a GIF with every frame.
        "bblmw.com/" in url -> {
            url + box
        }

        // Nexprint. WebP is a fifth of its JPEG, but a GIF would keep every frame.
        url.startsWith("https://np.nexprint.com/") -> {
            url + box + if (url.endsWith(".gif", ignoreCase = true)) "/format,jpg" else "/format,webp"
        }

        // Thingiverse pads photos with white to the box it names; "inside" doesn't, "we" won't enlarge
        // and "n=1" is a GIF's first frame.
        url.startsWith("https://resize.thingiverse.com/") -> {
            url
                .replaceFirst(Regex("&w=\\d+"), "&w=$size")
                .replaceFirst(Regex("&h=\\d+"), "&h=$size")
                .replace("&fit=contain", "&fit=inside")
                .replace("&n=-1", "&n=1") + "&we&output=webp"
        }

        url.startsWith("https://cdn.printpal.io/cdn-cgi/image/width=") -> {
            url.replaceFirst(Regex("width=\\d+"), "width=$size")
        }

        // Printables keeps copies in these boxes only; anything else answers 400.
        else -> {
            val (folder, name, type) = PRINTABLES_PHOTO.matchEntire(url)?.destructured ?: return url
            val copy =
                when {
                    size <= 240 -> "320x240"
                    size <= 512 -> "640x480"
                    size <= 1200 -> "1600x1200"
                    size <= PHOTO_WIDE -> "1920x1440"
                    else -> return url
                }
            "$folder/thumbs/inside/$copy/$type/$name.webp"
        }
    }
}

/**
 * Remote image loading for every picture in the app: one pooled HTTP client, a memory cache,
 * a disk cache of the bytes actually needed, and CDN-side resizing.
 *
 * It replaces the per-call `URL.openConnection()` loader that used to live in BrowseScreen.
 * That version paid a fresh TCP+TLS handshake per image and downloaded the site's original
 * (tens of megabytes for a MakerWorld photo) to paint a 56 dp tile, and kept everything in
 * memory only, so each app start fetched the whole gallery again.
 */
internal object ImageEngine {
    /** Refuse absurd responses outright; an unbounded readBytes() once OOMed the app. */
    private const val MAX_DOWNLOAD_BYTES = 8L * 1024 * 1024

    /** Total on-disk budget before the oldest cached images are dropped. */
    private const val MAX_DISK_BYTES = 64L * 1024 * 1024

    private var client: OkHttpClient? = null
    private var memory: LruCache<String, ImageBitmap>? = null
    private var diskRoot: File? = null

    /** What the cache folder holds, counted once and then kept up to date; -1 until then. */
    private var diskBytes = -1L

    /** The copies being loaded now. Only used on the main thread. */
    private val underWay = HashMap<String, Mutex>()

    /** Built once from the first composable that needs it; every caller shares the instance. */
    private fun ensure(context: Context): Boolean {
        if (memory != null) return true
        val app = context.applicationContext
        val dir = File(app.cacheDir, "imagecache").apply { mkdirs() }
        if (!dir.isDirectory) return false
        synchronized(this) {
            if (memory == null) {
                memory =
                    object : LruCache<String, ImageBitmap>(
                        minOf((Runtime.getRuntime().maxMemory() / 8).toInt(), 32 * 1024 * 1024),
                    ) {
                        // An ImageBitmap is not an android.graphics.Bitmap, so the size must be
                        // computed here; a wrong sizeOf turns the LRU into an unbounded map.
                        override fun sizeOf(
                            key: String,
                            value: ImageBitmap,
                        ): Int = value.width * value.height * 4
                    }
                // One client means one connection pool: images on the same host reuse a socket
                // instead of handshaking again, which dominated the old per-URL loader.
                client =
                    OkHttpClient
                        .Builder()
                        .connectTimeout(10, TimeUnit.SECONDS)
                        .readTimeout(15, TimeUnit.SECONDS)
                        .retryOnConnectionFailure(true)
                        .build()
                diskRoot = dir
            }
        }
        return memory != null
    }

    private fun key(
        url: String,
        maxDim: Int,
    ) = "$maxDim|$url"

    /** Memory-only lookup, cheap enough to call during composition. */
    fun peek(
        url: String?,
        maxDim: Int,
    ): ImageBitmap? {
        if (url == null) return null
        return memory?.get(key(url, maxDim))
    }

    /** The biggest copy of [url] in memory, whatever size it was asked for. */
    fun peekAny(url: String?): ImageBitmap? = url?.let { SIZES.reversed().firstNotNullOfOrNull { size -> peek(url, size) } }

    /**
     * Load a rendition: memory, then the byte cache on disk, then the network. Interruptible, so
     * that paging past a photo stops its download.
     */
    @MainThread
    suspend fun load(
        context: Context,
        url: String?,
        maxDim: Int,
    ): ImageBitmap? {
        if (url == null || !ensure(context)) return null
        peek(url, maxDim)?.let { return it }
        // A photo picked for full screen is wanted by the carousel behind it too, and a comment's author
        // by each of their replies: the second waits for the first one's copy.
        val key = key(url, maxDim)
        val turn = underWay.getOrPut(key) { Mutex() }
        try {
            return turn.withLock {
                peek(url, maxDim) ?: runInterruptible(Dispatchers.IO) {
                    // A bigger copy on disk will do as well as this size.
                    val sizes = listOf(maxDim) + SIZES.filter { it > maxDim }
                    (fromDisk(url, sizes, maxDim) ?: fetch(url, maxDim))?.also { keep(key, it) }
                }
            }
        } finally {
            if (!turn.isLocked) underWay.remove(key)
        }
    }

    /** A copy smaller than [PHOTO_PAGE] that is already on the phone, for until that one arrives. */
    suspend fun loadSmaller(
        context: Context,
        url: String,
    ): ImageBitmap? {
        if (!ensure(context)) return null
        return runInterruptible(Dispatchers.IO) { fromDisk(url, SIZES.filter { it < PHOTO_PAGE }.reversed(), PHOTO_PAGE) }
    }

    /** Files are named after the address they came from: sizes that share one share the file. */
    private fun fileFor(
        url: String,
        size: Int,
    ) = File(diskRoot, digest(sizedUrl(url, size)))

    private fun fromDisk(
        url: String,
        sizes: List<Int>,
        maxDim: Int,
    ): ImageBitmap? =
        sizes.map { fileFor(url, it) }.distinct().firstNotNullOfOrNull { file ->
            if (file.length() == 0L) return@firstNotNullOfOrNull null
            decode(ImageDecoder.createSource(file), maxDim)?.also {
                Log.d(IMAGE_LOG_TAG, "disk   ${maxDim}px ${url.hostOf()} ${file.length()}B")
            }
        }

    /** Remembered for the next time, unless it would push most other pictures out by itself. */
    private fun keep(
        key: String,
        bitmap: ImageBitmap,
    ) {
        val cache = memory ?: return
        if (bitmap.width * bitmap.height * 4 <= cache.maxSize() / 3) cache.put(key, bitmap)
    }

    private fun fetch(
        url: String,
        maxDim: Int,
    ): ImageBitmap? {
        val started = System.currentTimeMillis()
        return try {
            // The photo as it was uploaded, should the site not have it at this size.
            listOf(sizedUrl(url, maxDim), url).distinct().firstNotNullOfOrNull { address ->
                val bytes = download(address) ?: return@firstNotNullOfOrNull null
                decode(ImageDecoder.createSource(ByteBuffer.wrap(bytes)), maxDim)?.also { bitmap ->
                    writeCache(fileFor(url, maxDim), bytes)
                    Log.d(
                        IMAGE_LOG_TAG,
                        "net    ${maxDim}px ${url.hostOf()} ${bytes.size}B " +
                            "${System.currentTimeMillis() - started}ms -> ${bitmap.width}x${bitmap.height}",
                    )
                }
            }
        } catch (error: OutOfMemoryError) {
            memory?.evictAll()
            Log.w(IMAGE_LOG_TAG, "OOM fetching $url: ${error.message}")
            null
        } catch (error: Exception) {
            // Interrupted, the picture isn't wanted any more; that is no failure.
            if (!Thread.currentThread().isInterrupted) Log.w(IMAGE_LOG_TAG, "fetch failed for $url: ${error.message}")
            null
        }
    }

    /** What [address] answers; null if that is an error or more than [MAX_DOWNLOAD_BYTES]. */
    private fun download(address: String): ByteArray? =
        client!!.newCall(Request.Builder().url(address).build()).execute().use { response ->
            if (response.isSuccessful) {
                response.body
                    ?.takeIf { it.contentLength() <= MAX_DOWNLOAD_BYTES }
                    ?.byteStream()
                    ?.use { readCapped(it) }
            } else {
                Log.w(IMAGE_LOG_TAG, "http ${response.code} for $address")
                null
            }
        }

    /** Read at most [MAX_DOWNLOAD_BYTES]; returns null when the response is bigger. */
    private fun readCapped(input: java.io.InputStream): ByteArray? {
        return try {
            val out = java.io.ByteArrayOutputStream(64 * 1024)
            val chunk = ByteArray(64 * 1024)
            var total = 0L
            while (true) {
                val read = input.read(chunk)
                if (read < 0) break
                total += read
                if (total > MAX_DOWNLOAD_BYTES) return null
                out.write(chunk, 0, read)
            }
            out.toByteArray()
        } catch (_: OutOfMemoryError) {
            memory?.evictAll()
            null
        }
    }

    /**
     * Decodes to fit [maxDim]. ImageDecoder and not BitmapFactory, which ignores a photo's "this side
     * up" note, so that one in fourteen lay on its side, and only ever halves: a 2016 px photo wanted
     * at 1600 came back at 1008.
     */
    private fun decode(
        source: ImageDecoder.Source,
        maxDim: Int,
    ): ImageBitmap? =
        try {
            ImageDecoder
                .decodeBitmap(source) { decoder, info, _ ->
                    val cap = maxDim.coerceIn(64, PHOTO_DETAIL)
                    val longest = maxOf(info.size.width, info.size.height)
                    if (longest > cap) {
                        decoder.setTargetSize(
                            (info.size.width * cap / longest).coerceAtLeast(1),
                            (info.size.height * cap / longest).coerceAtLeast(1),
                        )
                    }
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    // A file that was uploaded broken shows what there is of it.
                    decoder.setOnPartialImageListener { true }
                }.asImageBitmap()
        } catch (_: OutOfMemoryError) {
            memory?.evictAll()
            null
        } catch (error: Exception) {
            Log.w(IMAGE_LOG_TAG, "can't decode: ${error.message}")
            null
        }

    /** Written under another name first: a write that is cut short must not leave half a picture. */
    private fun writeCache(
        file: File,
        bytes: ByteArray,
    ) {
        val part = File("${file.path}.${System.nanoTime()}")
        val stored =
            runCatching {
                part.writeBytes(bytes)
                part.renameTo(file)
            }.getOrDefault(false)
        if (stored) prune(bytes.size) else part.delete()
    }

    /** Keep the byte cache inside its budget by dropping the oldest files, a quarter of it at a time. */
    @Synchronized
    private fun prune(added: Int) {
        if (diskBytes >= 0) diskBytes += added
        if (diskBytes in 0..MAX_DISK_BYTES) return
        val files = diskRoot?.listFiles().orEmpty().map { Triple(it, it.lastModified(), it.length()) }
        diskBytes = files.sumOf { it.third }
        if (diskBytes <= MAX_DISK_BYTES) return
        for ((file, _, size) in files.sortedBy { it.second }) {
            if (diskBytes <= MAX_DISK_BYTES * 3 / 4) break
            if (file.delete()) diskBytes -= size
        }
    }

    private fun digest(key: String): String =
        MessageDigest.getInstance("SHA-1").digest(key.toByteArray()).joinToString("") {
            "%02x".format(it)
        }

    private fun String.hostOf(): String = substringAfter("://").substringBefore('/')
}

/**
 * Shows [url] at [maxDimPx], with any copy already in memory standing in until it arrives, so an
 * upgrade from a thumbnail to a full-size photo never flashes empty.
 */
@Composable
fun RemoteImage(
    url: String?,
    modifier: Modifier,
    contentScale: ContentScale = ContentScale.Crop,
    maxDimPx: Int = 192,
    background: Color = MaterialTheme.colorScheme.surfaceVariant,
) {
    val context = LocalContext.current
    var bitmap by remember(url, maxDimPx) { mutableStateOf(ImageEngine.peek(url, maxDimPx)) }
    val standIn = remember(url, maxDimPx) { ImageEngine.peekAny(url) }
    if (bitmap == null && url != null) {
        LaunchedEffect(url, maxDimPx) { bitmap = ImageEngine.load(context, url, maxDimPx) }
    }
    Box(
        modifier = modifier.background(background),
    ) {
        (bitmap ?: standIn)?.let {
            Image(
                bitmap = it,
                contentDescription = null,
                modifier = Modifier.matchParentSize(),
                contentScale = contentScale,
            )
        }
    }
}
