package world.yemyat.slicepilot.repo

import kotlinx.coroutines.delay
import org.json.JSONObject
import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import java.io.File
import java.io.IOException
import java.net.URLEncoder

/**
 * Cults3D (cults3d.com), read from the site's own pages through [CultsWeb]. Its official API is no way
 * in: it wants the key of a Cults account, which must never be in an app. Browsing needs no account. A
 * free creation is downloaded through the user's own, and a paid one on its own page, in
 * ui/Cults3dWebScreen.
 */
internal object Cults3dApi {
    /** How long a list may wait, unseen, for Cults' check to clear before a person is asked. */
    private const val LIST_PATIENCE_MS = 45_000L

    /** The same for a model page, which the user is looking at a spinner for. */
    private const val DETAIL_PATIENCE_MS = 8_000L

    private const val POPULAR_KEPT_MS = 6 * 60 * 60 * 1000L

    suspend fun search(
        web: CultsWeb,
        q: String,
        page: Int = 1,
    ): List<ModelListing> = parseRows(list(web, "/en/search?q=${URLEncoder.encode(q.trim(), "UTF-8")}&only_safe=true&page=$page"))

    /**
     * The site's Popular page with its Free filter on, so everything in it can be sliced. Its start is
     * kept in [cacheDir] for a while: the app opens on this list, and an unseen web page is a lot of work
     * for each launch.
     */
    suspend fun popular(
        web: CultsWeb,
        cacheDir: File,
        page: Int = 1,
    ): List<ModelListing> {
        val kept = File(cacheDir, "cults-popular.json").takeIf { page == 1 }
        if (kept != null && System.currentTimeMillis() - kept.lastModified() in 0..POPULAR_KEPT_MS) {
            runCatching { parseRows(JSONObject(kept.readText())) }.getOrNull()?.let { return it }
        }
        // Starting a web view holds up the screen for a moment, so the rest of the home feed goes first.
        if (page == 1) delay(1_000)
        val answer = list(web, "/en/creations/popular?only_free=true&only_safe=true&page=$page")
        return parseRows(answer).also { if (it.isNotEmpty()) runCatching { kept?.writeText(answer.toString()) } }
    }

    suspend fun detail(
        web: CultsWeb,
        listing: ModelListing,
    ): ModelDetail = parseDetail(listing, web.read("model(${JSONObject.quote(listing.id)})", DETAIL_PATIENCE_MS))

    suspend fun savedModels(web: CultsWeb): List<ModelListing> = parseRows(web.savedModels(DETAIL_PATIENCE_MS))

    private suspend fun list(
        web: CultsWeb,
        path: String,
    ): JSONObject = web.read("list(${JSONObject.quote(path)})", LIST_PATIENCE_MS)

    internal fun parseRows(answer: JSONObject): List<ModelListing> {
        val rows = answer.optJSONArray("rows") ?: return emptyList()
        return (0 until rows.length()).mapNotNull { i ->
            val row = rows.optJSONObject(i)
            val slug = row?.text("slug") ?: return@mapNotNull null
            ModelListing(
                source = ModelSource.CULTS3D.id,
                id = slug,
                name = row.text("name") ?: AppStrings.get(R.string.cl_untitled_model),
                author = null, // Cults' own cards don't name the designer either.
                thumbnailUrl = row.text("image")?.takeIf { it.startsWith("https://") },
                downloads = null,
                price = row.text("price"),
            )
        }
    }

    internal fun parseDetail(
        listing: ModelListing,
        o: JSONObject,
    ): ModelDetail {
        val pageUrl =
            o.text("url")?.takeIf(::isCultsUrl) ?: throw IOException(AppStrings.get(R.string.cl_cults_model_gone))
        val author = o.text("author")
        val price = o.text("price")
        val free = price == null && o.optBoolean("free")
        val images = o.strings("images").filter { it.startsWith("https://") }
        val description =
            listOfNotNull(
                price?.let { AppStrings.get(R.string.cl_cults_paid_model, it) },
                author?.takeIf { free && o.optBoolean("tip") }?.let { AppStrings.get(R.string.cl_cults_open_price, it) },
                o.text("description"),
                o.text("license"),
            ).joinToString("\n\n")
        val names = o.strings("files").map(::percentDecoded).filter(::isModelFile).distinct()
        return ModelDetail(
            listing =
                listing.copy(
                    name = o.text("name") ?: listing.name,
                    author = author,
                    thumbnailUrl = images.firstOrNull() ?: listing.thumbnailUrl,
                    downloads = o.optInt("downloads", -1).takeIf { it >= 0 },
                    price = price,
                ),
            description = description,
            images = images.ifEmpty { listOfNotNull(listing.thumbnailUrl) },
            likes = o.optInt("likes", -1).takeIf { it >= 0 },
            published = o.text("published")?.take(10),
            files = names.map { ModelFile(name = it, url = fileRef(listing.id, only = names.size == 1), sizeBytes = null) },
            webDownloadUrl = pageUrl.takeIf { !free },
        )
    }

    /** Stands for a file of a free creation; ModelBrowser turns it into a download when it is picked. */
    internal const val FILE_REF = "cults3d://file/"

    private fun fileRef(
        slug: String,
        only: Boolean,
    ) = "$FILE_REF$slug/${if (only) "only" else "one-of"}"

    /** The creation's slug, and whether the file is its only model file. */
    internal fun parseFileRef(ref: String): Pair<String, Boolean>? {
        val parts = ref.removePrefix(FILE_REF).split("/")
        return if (ref.startsWith(FILE_REF) && parts.size == 2 && parts[0].isNotBlank()) parts[0] to (parts[1] == "only") else null
    }

    /** True for https pages on cults3d.com itself or one of its subdomains. */
    internal fun isCultsUrl(url: String?): Boolean {
        val uri = runCatching { java.net.URI(url.orEmpty()) }.getOrNull() ?: return false
        val host = uri.host?.lowercase() ?: return false
        return uri.scheme.equals("https", ignoreCase = true) && (host == "cults3d.com" || host.endsWith(".cults3d.com"))
    }

    private fun JSONObject.strings(key: String): List<String> =
        optJSONArray(key)?.let { a -> (0 until a.length()).map { a.optString(it) } }.orEmpty()

    private fun JSONObject.text(key: String): String? =
        if (isNull(key)) null else optString(key, "").trim().takeIf { it.isNotBlank() }
}
