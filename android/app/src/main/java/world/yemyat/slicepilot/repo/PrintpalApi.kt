package world.yemyat.slicepilot.repo

import org.json.JSONArray
import org.json.JSONObject
import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

/**
 * PrintPal (printpal.io) community library. Every call here answers anonymously:
 *
 * - search: the site's public MCP endpoint (`POST /mcp`, JSON-RPC `tools/call search_3d_models`),
 *   the only keyword search that returns JSON. It takes `limit` (max 30) but no offset, so a search
 *   is one page.
 * - popular: `/model/get_explore_models?selectedTab=Popular&startIdx=N`, the feed behind
 *   printpal.io/explore, 9 rows per call.
 * - detail: the model page's schema.org `3DModel` JSON-LD (images, stats, author, free flag), its
 *   Quill description block, and the MCP `fetch` tool for the file format the page never names.
 * - download: `/model/download/<uid>` answers `{link, filename}` with an S3 link valid for an hour,
 *   so it is resolved at click time from a `printpal://file/<uid>` reference.
 *
 * Paid models carry `const price = N` > 0 (and `isAccessibleForFree: false`); their download goes
 * through the site's checkout, so they are listed without files.
 */
internal object PrintpalApi {
    private const val BASE = "https://printpal.io"
    private const val SEARCH_LIMIT = 30

    fun search(
        q: String,
        page: Int = 1,
    ): List<ModelListing> {
        if (page > 1) return emptyList() // no offset: the first page is all the tool serves
        val result =
            callTool(
                "search_3d_models",
                JSONObject().put("query", q).put("limit", SEARCH_LIMIT),
            )
        val rows = result.optJSONArray("results") ?: return emptyList()
        val out = ArrayList<ModelListing>(rows.length())
        for (i in 0 until rows.length()) {
            val o = rows.optJSONObject(i) ?: continue
            val uid = o.optString("uid", "").takeIf { it.isNotBlank() } ?: continue
            out.add(
                ModelListing(
                    source = ModelSource.PRINTPAL.id,
                    id = uid,
                    name = o.optString("title", "").trim().ifBlank { AppStrings.get(R.string.cl_untitled_model) },
                    author = o.optString("author", "").trim().takeIf { it.isNotBlank() && it != "null" },
                    thumbnailUrl = o.optString("thumbnail_url", "").takeIf { it.startsWith("http") }?.let { resized(it, THUMB_WIDTH) },
                    downloads = null,
                ),
            )
        }
        return out
    }

    fun popular(page: Int = 1): List<ModelListing> {
        val start = (page - 1).coerceAtLeast(0) * EXPLORE_PAGE
        val json = getJson("$BASE/model/get_explore_models?startIdx=$start&selectedTab=Popular")
        return parseExploreRows(json.optJSONArray("rows"))
    }

    internal fun parseExploreRows(rows: JSONArray?): List<ModelListing> {
        rows ?: return emptyList()
        val out = ArrayList<ModelListing>(rows.length())
        for (i in 0 until rows.length()) {
            val o = rows.optJSONObject(i) ?: continue
            val uid = o.optString("uid", "").takeIf { it.isNotBlank() } ?: continue
            out.add(
                ModelListing(
                    source = ModelSource.PRINTPAL.id,
                    id = uid,
                    name = o.optString("title", "").trim().ifBlank { AppStrings.get(R.string.cl_untitled_model) },
                    author =
                        (o.optString("display_name", "").takeIf { it.isNotBlank() && it != "null" }
                            ?: o.optString("username", "").takeIf { it.isNotBlank() && it != "null" }),
                    thumbnailUrl = o.optString("media", "").takeIf { it.startsWith("http") }?.let { resized(it, THUMB_WIDTH) },
                    downloads = null,
                ),
            )
        }
        return out
    }

    fun detail(listing: ModelListing): ModelDetail {
        val html = getText("$BASE/model/${listing.id}")
        val page = parseModelPage(html)
        // The page never says what the one download file is; the MCP record does ("stl", "3mf", "zip").
        val format =
            runCatching {
                callTool("fetch", JSONObject().put("id", "model:${listing.id}"))
                    .optJSONObject("metadata")
                    ?.optString("file_formats", "")
                    .orEmpty()
            }.getOrDefault("")
        val name = page.name ?: listing.name
        val files =
            if (page.paid) {
                emptyList()
            } else {
                listOfNotNull(modelFileFor(listing.id, name, format))
            }
        val paidNote =
            if (page.paid) AppStrings.get(R.string.cl_printpal_paid_model) + "\n\n" else ""
        return ModelDetail(
            listing =
                listing.copy(
                    name = name,
                    author = page.author ?: listing.author,
                    downloads = page.downloads ?: listing.downloads,
                    thumbnailUrl = listing.thumbnailUrl ?: page.images.firstOrNull(),
                ),
            description = (paidNote + page.description).trim(),
            images = page.images.ifEmpty { listOfNotNull(listing.thumbnailUrl) },
            likes = page.likes,
            published = page.published,
            files = files,
        )
    }

    /** The one file a PrintPal model downloads as, or null when its format can't be sliced. */
    internal fun modelFileFor(
        uid: String,
        title: String,
        formats: String,
    ): ModelFile? {
        val listed = formats.split(',', ' ', '/').map { it.trim().lowercase().removePrefix(".") }.filter { it.isNotEmpty() }
        val ext =
            when {
                // An unknown answer (empty fetch) falls back to STL, the library's usual upload;
                // a known but unsupported one (obj, glb) is left out rather than failing to open.
                listed.isEmpty() -> "stl"
                listed.none { it in SLICEABLE } -> return null
                // Several formats come as one ZIP. So do several files of one format, but nothing says
                // so before the download: ModelBrowser goes by what it got.
                else -> listed.singleOrNull() ?: "zip"
            }
        val base =
            title
                .trim()
                .replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1F]"), "_")
                .ifBlank { uid }
                .take(80)
        return ModelFile(name = "$base.$ext", url = "printpal://file/$uid", sizeBytes = null)
    }

    /** Fresh signed download URL for [uid] (valid one hour). */
    fun downloadLink(uid: String): String {
        val json = getJson("$BASE/model/download/$uid?")
        val link = json.optString("link", "")
        if (!link.startsWith("http")) {
            throw IOException(AppStrings.get(R.string.cl_printpal_no_download_link))
        }
        return link
    }

    internal data class ModelPage(
        val name: String?,
        val author: String?,
        val description: String,
        val images: List<String>,
        val likes: Int?,
        val downloads: Int?,
        val published: String?,
        val paid: Boolean,
    )

    internal fun parseModelPage(html: String): ModelPage {
        val ld =
            Regex("""<script type="application/ld\+json">(.*?)</script>""", RegexOption.DOT_MATCHES_ALL)
                .findAll(html)
                .mapNotNull { runCatching { JSONObject(it.groupValues[1]) }.getOrNull() }
                .firstOrNull { it.optString("@type") == "3DModel" }
        val images = ArrayList<String>()
        ld?.optJSONArray("image")?.let { arr ->
            for (i in 0 until arr.length().coerceAtMost(12)) {
                arr.optString(i, "").takeIf { it.startsWith("http") }?.let { images.add(resized(it, GALLERY_WIDTH)) }
            }
        }
        var likes: Int? = null
        var downloads: Int? = null
        ld?.optJSONArray("interactionStatistic")?.let { arr ->
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val n = o.optInt("userInteractionCount", -1).takeIf { it >= 0 } ?: continue
                when (o.optString("interactionType").substringAfterLast('/')) {
                    "LikeAction" -> likes = n
                    "DownloadAction" -> downloads = n
                }
            }
        }
        // The Quill block keeps paragraphs and headings; the JSON-LD copy has them run together.
        val descHtml =
            Regex("""<div id="content" class="[^"]*model-description[^"]*">(.*?)</div>""", RegexOption.DOT_MATCHES_ALL)
                .find(html)
                ?.groupValues
                ?.get(1)
        val description = stripHtml(descHtml ?: ld?.optString("description", "").orEmpty())
        val price =
            Regex("""const price = ([0-9.]+)""").find(html)?.groupValues?.get(1)?.toDoubleOrNull() ?: 0.0
        val paid = price > 0.0 || (ld?.has("isAccessibleForFree") == true && !ld.optBoolean("isAccessibleForFree", true))
        return ModelPage(
            name = ld?.optString("name", "")?.trim()?.takeIf { it.isNotBlank() },
            author = ld?.optJSONObject("author")?.optString("name", "")?.trim()?.takeIf { it.isNotBlank() },
            description = description,
            images = images,
            likes = likes,
            downloads = downloads,
            published = ld?.optString("datePublished", "")?.take(10)?.takeIf { it.length == 10 },
            paid = paid,
        )
    }

    /** Calls a read-only tool on PrintPal's public MCP endpoint and returns its structured result. */
    private fun callTool(
        name: String,
        arguments: JSONObject,
    ): JSONObject {
        val body =
            JSONObject()
                .put("jsonrpc", "2.0")
                .put("id", 1)
                .put("method", "tools/call")
                .put("params", JSONObject().put("name", name).put("arguments", arguments))
        val response = postJson("$BASE/mcp", body)
        response.optJSONObject("error")?.let {
            throw IOException("PrintPal: ${it.optString("message", "request failed")}")
        }
        val result = response.optJSONObject("result") ?: throw IOException("PrintPal: empty response")
        if (result.optBoolean("isError", false)) throw IOException("PrintPal: search failed")
        return result.optJSONObject("structuredContent") ?: JSONObject()
    }

    private fun getText(url: String): String {
        val conn = URL(url).openConnection() as HttpURLConnection
        conn.connectTimeout = 15_000
        conn.readTimeout = 20_000
        conn.instanceFollowRedirects = true
        conn.setRequestProperty("User-Agent", USER_AGENT)
        try {
            val code = conn.responseCode
            if (code == 404) throw IOException(AppStrings.get(R.string.cl_printpal_model_gone))
            if (code !in 200..299) throw IOException("HTTP $code from printpal.io")
            return conn.inputStream.bufferedReader().use { it.readText() }
        } finally {
            conn.disconnect()
        }
    }

    private const val EXPLORE_PAGE = 9
    private const val THUMB_WIDTH = 512
    private const val GALLERY_WIDTH = 1280
    private const val CDN = "https://cdn.printpal.io/"

    /**
     * Model images are stored as uploaded (3000 px PNGs of ~6 MB are common), so they go through
     * the CDN's Cloudflare resizer: `cdn-cgi/image/width=512/models/x.png` answers ~40 KB.
     */
    internal fun resized(
        url: String,
        width: Int,
    ): String =
        if (url.startsWith(CDN) && !url.startsWith("${CDN}cdn-cgi/")) {
            "${CDN}cdn-cgi/image/width=$width/" + url.removePrefix(CDN)
        } else {
            url
        }
    private val SLICEABLE = setOf("stl", "3mf", "zip")
}
