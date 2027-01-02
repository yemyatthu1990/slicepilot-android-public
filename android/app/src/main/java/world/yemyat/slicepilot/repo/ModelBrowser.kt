package world.yemyat.slicepilot.repo

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.SharedPreferences
import android.net.Uri
import androidx.browser.customtabs.CustomTabsIntent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import world.yemyat.slicepilot.tracking.EventNotifier
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.SignInForegroundService

/** A model as returned by a repository search. */
data class ModelListing(
    val source: String,
    val id: String,
    val name: String,
    val author: String?,
    val thumbnailUrl: String?,
    val downloads: Int?,
    /** True when the listing advertises parametric customization (MakerWorld MakerLab). */
    val customizable: Boolean = false,
    /** Formatted price when the site sells this model, null when it is free (or doesn't say). */
    val price: String? = null,
)

/** A downloadable file (STL / 3MF / ZIP) belonging to a listing. */
data class ModelFile(
    val name: String,
    val url: String,
    val sizeBytes: Long?,
    /** User agent of the in-app web page that offered this file; its cookies go with the download. */
    val webUserAgent: String? = null,
)

/**
 * A MakerWorld parametric (MakerLab) model: the downloadable 3MF is only the
 * default variant; customizations (engraved text, dimensions, fonts) are
 * rendered server-side by MakerWorld from the model's OpenSCAD or Fusion source.
 */
data class ParametricInfo(
    val designId: String,
    val unikey: String,
    val modelType: String, // "scad" | "f3d"
    val modelName: String,
    val modelUrl: String,
    val customizerUrl: String,
    val mobileUrl: String = "",
    /** Designer opted into MakerWorld's protected source (not publicly downloadable). */
    val isProtected: Boolean = false,
    val dirName: String = "",
    val modelFileName: String = "",
    /** Raw `fusionF3D.parameters` JSON string for Fusion `.f3d` models. */
    val fusionParameters: String = "",
    /** Optional `fusionF3D.fusionId` identifier for Fusion `.f3d` models. */
    val fusionId: String = "",
    /** Every customizable source file the design ships; the first entry matches the fields above. */
    val sourceFiles: List<SourceFile> = emptyList(),
) {
    /** Points this info at one specific [SourceFile] (used for multi-file parametric designs). */
    fun forFile(file: SourceFile): ParametricInfo {
        val modeSuffix =
            when {
                file.modelType == "f3d" -> "&isFusion=true"
                file.isProtected -> "&protected=true"
                else -> ""
            }
        return copy(
            unikey = file.unikey,
            modelType = file.modelType,
            modelName = file.modelName,
            modelUrl = file.modelUrl,
            isProtected = file.isProtected,
            dirName = file.dirName,
            modelFileName = file.modelFileName,
            fusionParameters = file.fusionParameters,
            fusionId = file.fusionId,
            customizerUrl =
                "https://makerworld.com/en/makerlab/parametricModelMaker?designId=$designId" +
                    "&modelName=" + URLEncoder.encode(file.modelName, "UTF-8") +
                    if (file.modelType == "f3d") {
                        "&unikey=${file.unikey}&isFusion=true"
                    } else if (file.isProtected) {
                        "&protected=true"
                    } else {
                        "&unikey=${file.unikey}"
                    },
            mobileUrl =
                "https://makerworld.com/en/makerlab-app/parametricModelMaker/edit?designId=$designId" +
                    "&unikey=${file.unikey}&local=en&source=model_page$modeSuffix",
        )
    }
}

/** One customizable source file (`.scad` or `.f3d`) inside a MakerWorld parametric design. */
data class SourceFile(
    val modelName: String,
    val modelFileName: String,
    val unikey: String,
    val modelType: String,
    val modelUrl: String = "",
    val isProtected: Boolean = false,
    val dirName: String = "",
    val fusionParameters: String = "",
    val fusionId: String = "",
)

/** One community comment on a model, as reported by the source site. */
data class ModelComment(
    val id: String,
    val author: String,
    val avatarUrl: String?,
    /** Source timestamp, e.g. "2023-10-18T12:59:39.766071+00:00". */
    val createdAt: String?,
    val text: String,
    /** Comments answering this one; empty on a reply itself. */
    val replies: List<ModelComment> = emptyList(),
    /** Photos the reviewer attached. Matrix renders them as a thumb strip with a "+N" tile,
     * and some Nexprint reviews are photos only. */
    val images: List<String> = emptyList(),
    /** Upvotes on this comment — Matrix prints "👍 0" under the body. */
    val likeCount: Int? = null,
    /** Answers it has — Matrix prints "💬 1". */
    val replyCount: Int? = null,
)

/**
 * One comments request's worth of rows, plus the comment count the source itself stated
 * when its response carries one. A live count from the comment list beats a counter cached
 * on the model: those keep counting deleted comments (Nexprint's `staticsModelCommentCount`
 * reported 6 on a model whose comment service returns 4).
 */
data class CommentPage(
    val rows: List<Pair<ModelComment, String?>> = emptyList(),
    /** What the source says it has, when its response says. */
    val total: Int? = null,
    /** Where the source's own numbering continues after this page, when rows carry more
     * comments than the source counts per row (Printables nests every reply inside its
     * root comment's row). Paged fetches use it instead of the cached row count. */
    val nextOffset: Int? = null,
)

/** Full detail of a model, shown when a search result is tapped. */
data class ModelDetail(
    val listing: ModelListing,
    val description: String,
    val images: List<String>,
    val likes: Int?,
    val published: String?,
    val files: List<ModelFile>,
    /**
     * Comments already fetched for this model. Sources that cannot report them yet
     * leave both defaults, so the UI can tell "none" (emptyList) from "unavailable" (null).
     */
    val comments: List<ModelComment> = emptyList(),
    /** Total on the site, which can be far larger than [comments]. */
    val commentsTotal: Int? = null,
    /** Present on MakerWorld parametric (MakerLab) models that can be customized before slicing. */
    val parametric: ParametricInfo? = null,
    /** Set when the site only hands out files on its own page: the download runs there, in a web view. */
    val webDownloadUrl: String? = null,
)

/** Per-source search results shown as one section in the combined results list. */
data class SourceSection(
    val source: ModelSource,
    val loading: Boolean = false,
    val results: List<ModelListing> = emptyList(),
    /** Last fetched page (page 1 is loaded by search/loadHome). */
    val page: Int = 1,
    /** More pages may exist: the list grid auto-fetches them while scrolling. */
    val hasMore: Boolean = false,
    val loadingMore: Boolean = false,
    /** Cults3D wants a person to pass its check before it shows this list. */
    val needsCheck: Boolean = false,
)

/** One signed-in site's remote saved / shortlisted / favorited models shown in the Files tab. */
data class SavedSourceState(
    val source: ModelSource,
    val loading: Boolean = false,
    val models: List<ModelListing> = emptyList(),
    val error: String? = null,
    val needsCheck: Boolean = false,
    val loaded: Boolean = false,
)

data class BrowseState(
    val query: String = "",
    /** Recent searches (newest first, up to [SearchHistory.MAX_ENTRIES]), persisted in prefs. */
    val searchHistory: List<String> = emptyList(),
    /** Sections always in the fixed display order of [ModelSource]. */
    val sections: List<SourceSection> = emptyList(),
    /** Remote saved / shortlisted / favorited models per signed-in site for the Files tab. */
    val savedModels: Map<ModelSource, SavedSourceState> = emptyMap(),
    /** True while the sections show each site's popular models (empty search bar). */
    val isHomeFeed: Boolean = false,
    val hasSearched: Boolean = false,
    val error: String? = null,
    val detail: ModelDetail? = null,
    val loadingDetail: Boolean = false,
    val downloadingFile: String? = null,
    /** File name whose star ("keep in My models") action is downloading. */
    val favoritingFile: String? = null,
    val downloadProgress: Int = 0,
    /** True while the first page of comments is being fetched for the open model. */
    val commentsLoading: Boolean = false,
    /** True while the next page of comments is being fetched. */
    val commentsLoadingMore: Boolean = false,
    /** The open model's comment source served its last page and has nothing more to
     * give, even though `commentsTotal` counts higher (deleted votes stay in site
     * counts, MakerWorld's pool ends below its header number). "Load more" is gone then. */
    val commentsExhausted: Boolean = false,
    /** Set when a comments page fails to load, so the section can offer a retry. */
    val commentsMoreError: String? = null,
    val bambuSignedIn: Boolean = false,
    val bambuSigningIn: Boolean = false,
    val bambuNeedsCode: Boolean = false,
    val bambuPendingEmail: String = "",
    val bambuPendingTfaKey: String = "",
    /** True when Bambu's login API asked for a CAPTCHA / web security check; UI hands off to the interactive WebView. */
    val bambuNeedsWebChallenge: Boolean = false,
    /**
     * Printables' account, in the same shape as the four fields above: the source is asked for its
     * credential when a download needs it, and the answer is a token rather than a session (repo/
     * PrintablesApi now refuses an anonymous `getDownloadLink`, so the bearer is what a file costs).
     */
    val printablesSignedIn: Boolean = false,
    val printablesSigningIn: Boolean = false,
    /** The Prusa Account last used, offered back by the form. The password is never kept. */
    val printablesEmail: String = "",
    /** The user's Cults3D account, needed for downloads only. The session itself is in the cookie store. */
    val cultsSignedIn: Boolean = false,
    val cultsSigningIn: Boolean = false,
    val cultsEmail: String = "",
    /** True while Cults wants its human check done; the UI shows that page, then calls [ModelBrowser.cultsCheckPassed]. */
    val cultsNeedsCheck: Boolean = false,
    /** The page to show when MakerWorld wants its human check done; it then goes on to [ModelBrowser.makerworldCheckPassed]. */
    val makerworldCheckUrl: String? = null,
)

/** Declaration order is the fixed section display order. */
enum class ModelSource(
    val id: String,
    val label: String,
) {
    MAKERWORLD("makerworld", "MakerWorld"),
    PRINTABLES("printables", "Printables"),
    THINGIVERSE("thingiverse", "Thingiverse"),
    NEXPRINT("nexprint", "Nexprint"),
    PRINTPAL("printpal", "PrintPal"),
    CULTS3D("cults3d", "Cults3D"),
    ;

    companion object {
        fun from(id: String): ModelSource = entries.firstOrNull { it.id == id } ?: PRINTABLES
    }
}

/**
 * Searches model repositories (MakerWorld, Printables, Thingiverse, Nexprint, PrintPal) through their web APIs
 * and downloads STL/3MF files into the work folder, feeding the existing
 * "open model" pipeline.
 */
class ModelBrowser(
    private val prefs: SharedPreferences,
    private val cacheDir: File,
    private val work: WorkFolder,
    private val cloudTokenProvider: () -> String? = { null },
    val favorites: FavoritesStore,
    /** Hosts the unseen web view Cults3D is read through (see [CultsWeb]). */
    appContext: Context,
) {
    private val cultsWeb = CultsWeb(appContext)

    /** What to run again once the user has passed Cults' check. */
    private var cultsRetry: (() -> Unit)? = null

    /** Checks shown since something last worked, so one that keeps coming back can't loop. */
    @Volatile private var cultsChecks = 0

    /** The last ZIP fetched from Cults by creation, so picking a second file of it is instant. */
    private var cultsArchive: Pair<String, File>? = null

    /** The last download that was a ZIP of several models, by its reference, kept while one is picked. */
    private var siteArchive: Pair<String, File>? = null

    /** The download is a ZIP with several models in it: the user has to pick one of [files]. */
    private class SeveralModels(val origin: String, val files: List<ModelFile>) : Exception()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private val _state = MutableStateFlow(BrowseState())
    val state: StateFlow<BrowseState> = _state.asStateFlow()

    /**
     * The text in the search bar, the same as [BrowseState.query]. The bar needs it at once: [state] comes back a
     * frame later, and a letter typed in between would be added to the older text and lose the one before it.
     */
    var searchText by mutableStateOf("")
        private set

    /** MakerWorld parametric-model customization (see [MakerworldCustomizer]). */
    val customizer = MakerworldCustomizer(prefs, work.dir)

    // Results cache keyed by "source|query", so re-visiting a tab is instant.
    private val resultsCache = HashMap<String, List<ModelListing>>()

    // Comment rows fetched per "source|id" (each with its parent id), so the next page
    // can be appended and the threads rebuilt. See loadComments / loadMoreComments.
    private val commentsCache = HashMap<String, MutableList<Pair<ModelComment, String?>>>()

    // The source's next-page offset per "source|id", where its rows hold more comments
    // than the source's own paging counts (see CommentPage.nextOffset); cached row size
    // would overshoot there.
    private val commentsOffsets = HashMap<String, Int>()

    // How many comments the comment service says "source|id" has, where it says so. It beats the
    // number on the model's page (see CommentPage).
    private val commentsTotals = HashMap<String, Int>()

    // "source|id" whose thread is finished: every page the source can serve has arrived,
    // even where that is fewer rows than `commentsTotal` — sites keep deleted comments in
    // their counts, and MakerWorld's comment pool ends below its header number. A fetch
    // that adds nothing marks the thread complete, so "Load more" disappears instead of
    // offering pages that add nothing.
    private val commentThreadsComplete = HashSet<String>()

    // "source|id" whose first comments page is in flight, so a tab switch can't
    // start the same request twice.
    private var commentsFetching: String? = null

    // Comment rows asked for per Printables request — Load-more advances its thread list
    // 10 roots at a time. The other sources fetch at their own size (see commentFetcher).
    private val commentsPageSize = 10
    private var searchGeneration = 0
    private var detailGeneration = 0
    private var homeLoaded = false

    // Active loopback HTTP server waiting for a Bambu third-party OAuth callback from Custom Tabs.
    private var bambuLoopbackServer: BambuLoopbackServer? = null

    /** Cache key for each source's popular-models (home feed) list. */
    private fun homeKey(source: ModelSource) = "${source.id}|@home"

    /** Per-source in-flight jobs for Files -> remote saved models. */
    private val savedJobs = mutableMapOf<ModelSource, Job>()

    val bambuToken: String
        get() = world.yemyat.slicepilot.cloud.auth.SecureTokenStore.getString(prefs, "bambu_token").orEmpty()

    private val bambuUid: String
        get() = prefs.getString("bambu_uid", "").orEmpty()

    /** True when the Elegoo Cloud account has an active bearer token (used for Nexprint). */
    val hasNexprintSession: Boolean
        get() = !cloudTokenProvider().isNullOrBlank()

    /**
     * Adopts a sign-in completed inside the in-app MakerWorld WebView so one
     * sign-in covers API downloads, native customization, and protected pages.
     */
    fun bambuAdoptSession(
        access: String,
        refresh: String,
        uid: String,
    ) {
        if (access.isBlank()) return
        prefs
            .edit()
            .apply {
                world.yemyat.slicepilot.cloud.auth.SecureTokenStore.putString(this, "bambu_token", access)
                if (refresh.isNotBlank()) {
                    world.yemyat.slicepilot.cloud.auth.SecureTokenStore.putString(this, "bambu_refresh_token", refresh)
                }
                if (uid.isNotBlank()) putString("bambu_uid", uid)
            }.apply()
        _state.update {
            it.copy(
                bambuSignedIn = true,
                bambuSigningIn = false,
                bambuNeedsCode = false,
                bambuPendingEmail = "",
                bambuPendingTfaKey = "",
                bambuNeedsWebChallenge = false,
                savedModels = it.savedModels - ModelSource.MAKERWORLD,
                error = null,
            )
        }
    }

    /** The Prusa Account credential Printables needs, and the source of [printablesToken]. Declared here
     * because [init] reads it before the members that use it are reached. */
    private val printablesAuth = PrintablesAuth(prefs)

    init {
        val savedHistory = SearchHistory.decode(prefs.getString(SearchHistory.PREFS_KEY, null))
        _state.value =
            _state.value.copy(
                searchHistory = savedHistory,
                bambuSignedIn = bambuToken.isNotBlank(),
                // An expired token still counts as signed in: resolveUrl refreshes it before a download.
                printablesSignedIn = printablesAuth.stored != null,
                printablesEmail = printablesAuth.savedEmail,
                cultsSignedIn = prefs.getBoolean(KEY_CULTS_SIGNED_IN, false),
                cultsEmail = prefs.getString(KEY_CULTS_EMAIL, "").orEmpty(),
            )
        PrintablesApi.accessToken = printablesAuth.stored?.accessToken.orEmpty()
        PrintablesApi.onTokenRejected = ::printablesTokenRejected
        // A Google sign-in whose answer arrived after the process was recreated.
        PrintablesAuth.takeStashedCallback()?.let { onPrintablesCallback(it) }
        // Debug aid: `touch cache/dump-html` to capture scraped MakerWorld pages.
        MakerworldApi.dumpDir = File(cacheDir, "dump").takeIf { File(cacheDir, "dump-html").exists() }
    }

    fun bambuLogin(
        email: String,
        password: String,
        onDone: () -> Unit,
    ) {
        if (_state.value.bambuSigningIn) return
        _state.value = _state.value.copy(bambuSigningIn = true, bambuNeedsWebChallenge = false, error = null)
        scope.launch {
            try {
                val session = withContext(Dispatchers.IO) { MakerworldApi.bambuLogin(email.trim(), password) }
                bambuAdoptSession(session.accessToken, session.refreshToken, session.uid)
                onDone()
            } catch (e: MakerworldApi.BambuVerificationRequired) {
                _state.value =
                    _state.value.copy(
                        bambuSigningIn = false,
                        bambuNeedsCode = true,
                        bambuPendingEmail = email.trim(),
                        bambuPendingTfaKey = "",
                        error = null,
                    )
            } catch (e: MakerworldApi.BambuTfaRequired) {
                _state.value =
                    _state.value.copy(
                        bambuSigningIn = false,
                        bambuNeedsCode = true,
                        bambuPendingEmail = email.trim(),
                        bambuPendingTfaKey = e.tfaKey,
                        error = null,
                    )
            } catch (e: MakerworldApi.BambuCaptchaRequired) {
                _state.value =
                    _state.value.copy(
                        bambuSigningIn = false,
                        bambuNeedsCode = false,
                        bambuPendingTfaKey = "",
                        bambuNeedsWebChallenge = true,
                        error = null,
                    )
            } catch (e: Exception) {
                _state.value = _state.value.copy(bambuSigningIn = false, error = readable(e))
            }
        }
    }

    /** Clears the one-shot CAPTCHA handoff flag once the interactive WebView opens. */
    fun bambuConsumeWebChallenge() {
        if (!_state.value.bambuNeedsWebChallenge) return
        _state.value = _state.value.copy(bambuNeedsWebChallenge = false)
    }

    /**
     * Drops a pending emailed/TFA code without using it — returns to the email + password step.
     */
    fun bambuCancelVerification() {
        if (!_state.value.bambuNeedsCode && !_state.value.bambuNeedsWebChallenge) return
        _state.value =
            _state.value.copy(
                bambuNeedsCode = false,
                bambuPendingEmail = "",
                bambuPendingTfaKey = "",
                bambuNeedsWebChallenge = false,
                error = null,
            )
    }

    fun bambuVerify(
        code: String,
        onDone: () -> Unit,
    ) {
        if (_state.value.bambuSigningIn) return
        val email = _state.value.bambuPendingEmail
        val tfaKey = _state.value.bambuPendingTfaKey
        _state.value = _state.value.copy(bambuSigningIn = true, error = null)
        scope.launch {
            try {
                val session =
                    withContext(Dispatchers.IO) {
                        if (tfaKey.isNotBlank()) {
                            MakerworldApi.bambuLoginWithTfa(tfaKey, code.trim())
                        } else {
                            MakerworldApi.bambuLoginWithCode(email, code.trim())
                        }
                    }
                bambuAdoptSession(session.accessToken, session.refreshToken, session.uid)
                onDone()
            } catch (e: MakerworldApi.BambuCaptchaRequired) {
                _state.value =
                    _state.value.copy(
                        bambuSigningIn = false,
                        bambuNeedsCode = false,
                        bambuPendingTfaKey = "",
                        bambuNeedsWebChallenge = true,
                        error = null,
                    )
            } catch (e: Exception) {
                _state.value = _state.value.copy(bambuSigningIn = false, error = readable(e))
            }
        }
    }

    /**
     * One-tap "Sign in with Google" for MakerWorld: spins up a loopback listener on `127.0.0.1`,
     * opens Bambu Lab's third-party Google OAuth URL in a Chrome Custom Tab, and exchanges the
     * returned single-use ticket for a normal Bambu bearer token.
     */
    fun bambuStartGoogleSignIn(context: Context) {
        if (_state.value.bambuSigningIn) return
        bambuLoopbackServer?.close()
        val server =
            try {
                BambuLoopbackServer { result ->
                    bambuLoopbackServer = null
                    scope.launch {
                        when (result) {
                            is BambuSocialLogin.CallbackResult.Ticket -> {
                                _state.value = _state.value.copy(bambuSigningIn = true, error = null)
                                try {
                                    val session = BambuSocialLogin.exchangeTicketWithRetry(result.ticket)
                                    bambuAdoptSession(session.accessToken, session.refreshToken, session.uid)
                                    EventNotifier.trackEvent("makerworld_login_success", mapOf("method" to "google"))
                                } catch (e: Exception) {
                                    BambuSocialLogin.trackFailure("makerworld", e.message)
                                    _state.value = _state.value.copy(bambuSigningIn = false, error = readable(e))
                                }
                            }

                            is BambuSocialLogin.CallbackResult.DirectToken -> {
                                _state.value = _state.value.copy(bambuSigningIn = true, error = null)
                                BambuSocialLogin.awaitAppReturn()
                                val uid =
                                    withContext(Dispatchers.IO) {
                                        BambuSocialLogin.fetchProfileUid(result.accessToken)
                                    }
                                bambuAdoptSession(result.accessToken, result.refreshToken, uid)
                                EventNotifier.trackEvent("makerworld_login_success", mapOf("method" to "google"))
                            }

                            is BambuSocialLogin.CallbackResult.Error -> {
                                BambuSocialLogin.trackFailure("makerworld", result.message)
                                _state.value =
                                    _state.value.copy(
                                        bambuSigningIn = false,
                                        error = result.message,
                                    )
                            }
                        }
                    }
                }
            } catch (e: Exception) {
                _state.value = _state.value.copy(error = AppStrings.get(R.string.cl_google_sign_in_start_failed, readable(e)))
                return
            }
        bambuLoopbackServer = server
        val authUrl = BambuSocialLogin.thirdPartySignInUrl(server.baseUrl, BambuSocialLogin.PROVIDER_GOOGLE)
        try {
            BambuSocialLogin.armAppReturnSignal()
            CustomTabsIntent.Builder().build().launchUrl(context, Uri.parse(authUrl))
            SignInForegroundService.start(context, "makerworld") { server.answered }
            EventNotifier.trackEvent("makerworld_social_sign_in_started", mapOf("provider" to "google"))
        } catch (_: ActivityNotFoundException) {
            BambuSocialLogin.notifyAppReturned()
            server.close()
            bambuLoopbackServer = null
            _state.value =
                _state.value.copy(
                    error = AppStrings.get(R.string.cl_no_browser_google_sign_in),
                )
        }
    }

    val thingiverseToken: String
        get() =
            world.yemyat.slicepilot.cloud.auth.SecureTokenStore
                .getString(prefs, "thingiverse_token")
                ?.takeIf { it.isNotBlank() }
                ?: DEFAULT_THINGIVERSE_TOKEN

    fun setThingiverseToken(token: String) {
        world.yemyat.slicepilot.cloud.auth.SecureTokenStore.putString(prefs, "thingiverse_token", token.trim())
        _state.value = _state.value.copy(error = null)
    }

    // --- Printables: one credential, then every call carries it --------------------------------------
    // MakerWorld answers with a Bambu bearer and Nexprint with an Elegoo one; Printables answers with a
    // Prusa Account bearer (repo/PrintablesAuth). The account can be asked in two ways and the app uses
    // both, exactly as those two sources are asked: [printablesLogin] types it (OAuth2's `password`
    // grant), and [printablesStartGoogleSignIn] hands the provider's own page to a Chrome Custom Tab the
    // way [bambuStartGoogleSignIn] does - the page does the Google/Apple/Facebook hop and comes back with
    // an authorization code, because the token endpoint cannot trade a Google id_token we got ourselves.

    /** True when this build can run the browser (OAuth/Google) sign-in: a client id plus its registered redirect. */
    val printablesOauthConfigured: Boolean
        get() = printablesAuth.isBrowserSignInConfigured

    /** Which OAuth button launched the in-flight Custom Tab (`"google"` or `"browser"`). */
    private var printablesPendingAuthMethod: String = "browser"

    /** The bearer Printables' API is called with; empty when signed out, which still leaves search open. */
    val printablesToken: String
        get() = printablesAuth.accessToken

    /** Keeps storage, the API and the UI on one token, whichever route produced it. */
    private fun printablesAdopt(tokens: PrintablesTokens?) {
        printablesAuth.save(tokens)
        PrintablesApi.accessToken = tokens?.accessToken.orEmpty()
        _state.update {
            it.copy(
                printablesSignedIn = !tokens?.accessToken.isNullOrBlank(),
                printablesSigningIn = false,
                savedModels = it.savedModels - ModelSource.PRINTABLES,
                error = null,
            )
        }
    }

    /**
     * Signs in with an email and a password, then calls [onDone] so the file picker the user asked for can
     * open - the same contract as [bampoline] and Nexprint's sign-in dialog use. A wrong password shows
     * the account's own sentence and keeps the previous token: a typo must not sign anyone out.
     */
    fun printablesLogin(
        email: String,
        password: String,
        onDone: () -> Unit = {},
    ) {
        if (_state.value.printablesSigningIn) return
        _state.value = _state.value.copy(printablesSigningIn = true, error = null)
        scope.launch {
            when (val result = withContext(Dispatchers.IO) { printablesAuth.loginBlocking(email, password) }) {
                is PrintablesLogin.Success -> {
                    printablesAdopt(result.tokens)
                    _state.value = _state.value.copy(printablesEmail = email.trim())
                    EventNotifier.trackEvent("printables_login_success", mapOf("method" to "password"))
                    onDone()
                }

                is PrintablesLogin.Failure ->
                    _state.value = _state.value.copy(printablesSigningIn = false, error = result.message)
            }
        }
    }

    /**
     * One-tap "Continue with Google" (opens Prusa Account's `/login/google` social entry in a
     * Chrome Custom Tab with a fresh PKCE verifier).
     */
    fun printablesStartGoogleSignIn(context: Context) {
        printablesStartOAuthSignIn(context, service = "google")
    }

    /**
     * "Sign in via browser" (opens Prusa Account's `/o/authorize/` page directly in a Chrome Custom
     * Tab with a fresh PKCE verifier), offering email/password, 2FA, Apple, Google, and SSO on
     * Prusa's own web login page.
     */
    fun printablesStartBrowserSignIn(context: Context) {
        printablesStartOAuthSignIn(context, service = null)
    }

    private fun printablesStartOAuthSignIn(
        context: Context,
        service: String?,
    ) {
        if (_state.value.printablesSigningIn) return
        val url = printablesAuth.startSignIn(service = service) ?: return
        val method = if (service.isNullOrBlank()) "browser" else service
        printablesPendingAuthMethod = method
        PrintablesAuth.armCallback { callback -> onPrintablesCallback(callback) }
        try {
            CustomTabsIntent.Builder().build().launchUrl(context, Uri.parse(url))
            // Not marked as signing in: backing out of the tab sends no answer, and a busy flag nobody
            // clears would lock the form. The dialog resumes on its own once printablesSignedIn flips.
            _state.value = _state.value.copy(error = null)
            if (service.isNullOrBlank()) {
                EventNotifier.trackEvent("printables_browser_sign_in_started")
            } else {
                EventNotifier.trackEvent("printables_social_sign_in_started", mapOf("provider" to service))
            }
        } catch (_: ActivityNotFoundException) {
            PrintablesAuth.clearCallback()
            _state.value =
                _state.value.copy(
                    printablesSigningIn = false,
                    error =
                        if (service.isNullOrBlank()) {
                            AppStrings.get(R.string.cl_no_browser_sign_in)
                        } else {
                            AppStrings.get(R.string.cl_no_browser_google_sign_in)
                        },
                )
        }
    }

    /**
     * The Custom Tab's answer, routed here by `MainActivity.handleAuthLink` through the one-shot handler
     * [printablesStartOAuthSignIn] armed. Spends the code at `/o/token/` and adopts the token.
     */
    fun onPrintablesCallback(url: String) {
        val method = printablesPendingAuthMethod
        scope.launch {
            when (val result = withContext(Dispatchers.IO) { printablesAuth.completeSignIn(url) }) {
                is PrintablesLogin.Success -> {
                    printablesAdopt(result.tokens)
                    _state.value = _state.value.copy(printablesEmail = printablesAuth.savedEmail)
                    EventNotifier.trackEvent("printables_login_success", mapOf("method" to method))
                }

                is PrintablesLogin.Failure ->
                    _state.value = _state.value.copy(printablesSigningIn = false, error = result.message)

                // Another copy of this answer was first. It may have signed in from a page that is closed by now.
                null -> printablesAuth.stored?.let(::printablesAdopt)
            }
        }
    }

    /** Forgets the Prusa Account. The source stays browsable; only downloads need the credential again. */
    fun printablesSignOut() {
        printablesAdopt(null)
        _state.value = _state.value.copy(printablesEmail = "")
    }

    /** Signs in to the user's Cults3D account; the password goes to Cults and is not stored. */
    fun cultsLogin(
        email: String,
        password: String,
        onDone: () -> Unit = {},
    ) {
        if (_state.value.cultsSigningIn) return
        _state.update { it.copy(cultsSigningIn = true, error = null) }
        scope.launch {
            try {
                val accepted = onCults { it.signIn(email.trim(), password) }
                if (accepted) {
                    prefs.edit().putString(KEY_CULTS_EMAIL, email.trim()).apply()
                    _state.update { it.copy(cultsSigningIn = false, cultsEmail = email.trim()) }
                    cultsSignedIn("password")
                    onDone()
                } else {
                    _state.update { it.copy(cultsSigningIn = false, error = AppStrings.get(R.string.cl_cults_wrong_login)) }
                }
            } catch (e: CultsCheckNeeded) {
                _state.update { it.copy(cultsSigningIn = false) }
                askCultsCheck { cultsLogin(email, password, onDone) }
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                android.util.Log.w("ModelBrowser", "cults sign-in failed", e)
                _state.update { it.copy(cultsSigningIn = false, error = readable(e)) }
            }
        }
    }

    /** The cookie store now holds a Cults session, from the form above or a Google sign-in. */
    fun cultsSignedIn(method: String) {
        prefs.edit().putBoolean(KEY_CULTS_SIGNED_IN, true).apply()
        _state.update {
            it.copy(
                cultsSignedIn = true,
                savedModels = it.savedModels - ModelSource.CULTS3D,
                error = null,
            )
        }
        EventNotifier.trackEvent("cults_login_success", mapOf("method" to method))
    }

    private suspend fun <T> onCults(block: suspend (CultsWeb) -> T): T = block(cultsWeb).also { cultsChecks = 0 }

    /** The user is ready to pass the check a Cults3D list is waiting for. */
    fun cultsCheckForList() {
        val q = _state.value.query.trim().takeIf { !_state.value.isHomeFeed }
        askCultsCheck { loadSection(ModelSource.CULTS3D, q) }
    }

    /** The user is ready to pass the check Cults3D saved models are waiting for. */
    fun cultsCheckForSaved() {
        askCultsCheck { refreshSavedSource(ModelSource.CULTS3D) }
    }

    private fun askCultsCheck(retry: () -> Unit) {
        if (++cultsChecks > 2) {
            cultsChecks = 0
            _state.update { it.copy(error = AppStrings.get(R.string.cl_cults_check_failed)) }
            return
        }
        cultsRetry = retry
        _state.update { it.copy(cultsNeedsCheck = true, error = null) }
    }

    /** The user got past Cults' check: carry on with whatever ran into it. */
    fun cultsCheckPassed() {
        android.webkit.CookieManager.getInstance().flush()
        val retry = cultsRetry
        cultsRetry = null
        cultsCheckCancelled()
        retry?.invoke()
    }

    fun cultsCheckCancelled() {
        // Backing out is the user's choice, not another failed round; passing keeps the count.
        if (cultsRetry != null) cultsChecks = 0
        cultsRetry = null
        _state.update { it.copy(cultsNeedsCheck = false) }
    }

    /** The file MakerWorld wants its check for, and what to do once its page has handed it over. */
    private var makerworldCheck: Pair<ModelFile, (ModelFile) -> Unit>? = null

    private fun askMakerworldCheck(
        file: ModelFile,
        resume: (ModelFile) -> Unit,
    ) {
        // Nobody is waiting for the file any more once its model has been closed.
        val detail = _state.value.detail?.takeIf { file in it.files } ?: return
        makerworldCheck = file to resume
        EventNotifier.trackEvent("makerworld_check_shown")
        _state.update { it.copy(makerworldCheckUrl = MakerworldApi.pageUrl(detail.listing.id, file.url)) }
    }

    /** The user got past MakerWorld's check, and its page leads to [url], a file called [name]. */
    fun makerworldCheckPassed(
        url: String,
        name: String,
    ) {
        val (file, resume) = makerworldCheck ?: return
        makerworldCheckCancelled()
        EventNotifier.trackEvent("makerworld_check_passed")
        // The page has the designer's other files as well. Those keep their own name.
        val asked = name.substringAfterLast('.').equals(file.name.substringAfterLast('.'), ignoreCase = true)
        resume(file.copy(name = if (asked) file.name else name, url = url))
    }

    fun makerworldCheckCancelled() {
        makerworldCheck = null
        _state.update { it.copy(makerworldCheckUrl = null) }
    }

    private fun cultsSignedOut() {
        prefs.edit().putBoolean(KEY_CULTS_SIGNED_IN, false).apply()
        _state.update { it.copy(cultsSignedIn = false, savedModels = it.savedModels - ModelSource.CULTS3D) }
    }

    /**
     * Loads remote saved / shortlisted / favorited models for each signed-in site in [sources].
     * Removes cached state for sites that are no longer signed in. Skips already-loaded or
     * in-flight sources unless [force] is true.
     */
    fun loadSavedModels(
        sources: List<ModelSource>,
        force: Boolean = false,
    ) {
        val active = sources.toSet()
        savedJobs.keys.filter { it !in active }.forEach { removed ->
            savedJobs.remove(removed)?.cancel()
        }
        _state.update { st ->
            val kept = st.savedModels.filterKeys { it in active }
            if (kept.size == st.savedModels.size) st else st.copy(savedModels = kept)
        }
        for (source in sources) {
            val cur = _state.value.savedModels[source]
            if (force || (cur?.loaded != true && cur?.loading != true)) {
                refreshSavedSource(source)
            }
        }
    }

    /** Refreshes the remote saved models for a single signed-in [source]. */
    fun refreshSavedSource(source: ModelSource) {
        savedJobs.remove(source)?.cancel()
        _state.update { st ->
            val prev = st.savedModels[source]
            st.copy(
                savedModels =
                    st.savedModels +
                        (
                            source to
                                SavedSourceState(
                                    source = source,
                                    loading = true,
                                    models = prev?.models.orEmpty(),
                                    error = null,
                                    needsCheck = false,
                                    loaded = prev?.loaded ?: false,
                                )
                        ),
            )
        }
        savedJobs[source] =
            scope.launch {
                try {
                    val items =
                        when (source) {
                            ModelSource.MAKERWORLD -> {
                                val tok = bambuToken
                                if (tok.isBlank()) {
                                    emptyList()
                                } else {
                                    withContext(Dispatchers.IO) { MakerworldApi.savedModels(tok, bambuUid) }
                                }
                            }

                            ModelSource.PRINTABLES -> {
                                withContext(Dispatchers.IO) {
                                    printablesEnsureFreshToken()
                                    PrintablesApi.savedModels()
                                }
                            }

                            ModelSource.NEXPRINT -> {
                                val tok = cloudTokenProvider()
                                if (tok.isNullOrBlank()) {
                                    emptyList()
                                } else {
                                    withContext(Dispatchers.IO) { NexprintApi.savedModels(tok) }
                                }
                            }

                            ModelSource.CULTS3D -> {
                                onCults { Cults3dApi.savedModels(it) }
                            }

                            else -> {
                                emptyList()
                            }
                        }
                    _state.update { st ->
                        st.copy(
                            savedModels =
                                st.savedModels +
                                    (
                                        source to
                                            SavedSourceState(
                                                source = source,
                                                loading = false,
                                                models = items,
                                                error = null,
                                                needsCheck = false,
                                                loaded = true,
                                            )
                                    ),
                        )
                    }
                } catch (_: CancellationException) {
                    return@launch
                } catch (_: CultsCheckNeeded) {
                    _state.update { st ->
                        val prev = st.savedModels[source]
                        st.copy(
                            savedModels =
                                st.savedModels +
                                    (
                                        source to
                                            SavedSourceState(
                                                source = source,
                                                loading = false,
                                                models = prev?.models.orEmpty(),
                                                error = null,
                                                needsCheck = true,
                                                loaded = prev?.loaded ?: false,
                                            )
                                    ),
                        )
                    }
                } catch (e: Exception) {
                    if (e is CultsSignedOut) {
                        cultsSignedOut()
                        return@launch
                    }
                    android.util.Log.w("ModelBrowser", "saved models failed for ${source.id}: ${e.message}", e)
                    _state.update { st ->
                        val prev = st.savedModels[source]
                        st.copy(
                            savedModels =
                                st.savedModels +
                                    (
                                        source to
                                            SavedSourceState(
                                                source = source,
                                                loading = false,
                                                models = prev?.models.orEmpty(),
                                                error = readable(e),
                                                needsCheck = false,
                                                loaded = prev?.loaded ?: false,
                                            )
                                    ),
                        )
                    }
                }
            }
    }

    /** Fetches the creation's ZIP and returns the picked file from it. */
    private suspend fun fetchFromCults(file: ModelFile): String {
        val (slug, only) = Cults3dApi.parseFileRef(file.url) ?: throw IOException("Bad Cults3D file reference.")
        val cached = cultsArchive?.takeIf { it.first == slug && it.second.isFile }?.second
        val archive =
            cached ?: run {
                val offered = onCults { it.freeDownload(slug) }.copy(name = "cults-$slug.zip")
                val old = cultsArchive
                File(withContext(Dispatchers.IO) { downloadFile(offered) }).also {
                    cultsArchive = slug to it
                    if (old != null && old.second != it) old.second.delete()
                }
            }
        return withContext(Dispatchers.IO) { extractFromModelZip(archive.path, file.name, only) }
    }

    private suspend fun fetchModel(file: ModelFile): String =
        if (file.url.startsWith(Cults3dApi.FILE_REF)) {
            fetchFromCults(file)
        } else {
            withContext(Dispatchers.IO) {
                if (file.webUserAgent != null) fetchFromWebPage(file) else fetchFromSite(file)
            }
        }

    private fun fetchFromWebPage(file: ModelFile): String {
        val got = downloadFile(file)
        return unwrapModelZip(got).also { if (it != got) File(got).delete() }
    }

    /**
     * Downloads [file] and returns the model in it. Sites pack several files into one ZIP, and PrintPal
     * doesn't even say so; with more than one model inside, [SeveralModels] asks which one it should be.
     */
    private fun fetchFromSite(file: ModelFile): String {
        val (origin, picked) = splitZipRef(file.url)
        siteArchive?.takeIf { picked != null && it.first == origin && it.second.isFile }?.let {
            return extractZipEntry(it.second, picked!!, file.name).path
        }
        val got = File(downloadFile(file.copy(url = origin)))
        val models = modelsInZip(got, file) ?: return got.path
        // Out of the way first: a file inside may have the very name the ZIP was saved under.
        val archive = File(got.parentFile, "site-models.zip")
        archive.delete()
        if (!got.renameTo(archive)) throw IOException(AppStrings.get(R.string.cl_network_request_failed))
        siteArchive = origin to archive
        if (picked != null) return extractZipEntry(archive, picked, file.name).path
        val only = models.singleOrNull() ?: throw SeveralModels(origin, models)
        // It keeps the name the user tapped; the one inside is often the site's own.
        val name = "${File(file.name).nameWithoutExtension}.${File(only.name).extension}"
        return extractZipEntry(archive, splitZipRef(only.url).second!!, name).path
    }

    /** Puts the models found in a ZIP in the place of the one file the open page listed. */
    private fun showZipModels(found: SeveralModels) =
        _state.update { st ->
            val detail = st.detail ?: return@update st
            if (detail.files.none { it.url == found.origin }) return@update st
            st.copy(detail = detail.copy(files = detail.files.flatMap { if (it.url == found.origin) found.files else listOf(it) }))
        }

    fun setQuery(q: String) {
        searchText = q
        _state.update { it.copy(query = q) }
        // Clearing the search bar goes back to the popular-models home feed.
        if (q.isBlank() && _state.value.hasSearched) loadHome()
    }

    private suspend fun searchSource(
        source: ModelSource,
        q: String,
        page: Int = 1,
    ): List<ModelListing> =
        when (source) {
            ModelSource.PRINTABLES -> {
                PrintablesApi.search(q, page)
            }

            ModelSource.THINGIVERSE -> {
                if (thingiverseToken.isBlank()) {
                    emptyList()
                } else {
                    ThingiverseApi.search(q, thingiverseToken, page)
                }
            }

            ModelSource.NEXPRINT -> {
                NexprintApi.search(q, page)
            }

            ModelSource.PRINTPAL -> {
                PrintpalApi.search(q, page)
            }

            ModelSource.CULTS3D -> {
                onCults { Cults3dApi.search(it, q, page) }
            }

            ModelSource.MAKERWORLD -> {
                MakerworldApi.search(q, page, bambuToken.takeIf { it.isNotBlank() })
            }
        }

    private suspend fun popularSource(
        source: ModelSource,
        page: Int = 1,
    ): List<ModelListing> =
        when (source) {
            ModelSource.PRINTABLES -> {
                PrintablesApi.popular(page)
            }

            ModelSource.THINGIVERSE -> {
                if (thingiverseToken.isBlank()) {
                    emptyList()
                } else {
                    ThingiverseApi.popular(thingiverseToken, page)
                }
            }

            ModelSource.NEXPRINT -> {
                NexprintApi.popular(page)
            }

            ModelSource.PRINTPAL -> {
                PrintpalApi.popular(page)
            }

            ModelSource.CULTS3D -> {
                onCults { Cults3dApi.popular(it, cacheDir, page) }
            }

            ModelSource.MAKERWORLD -> {
                MakerworldApi.popular(page, bambuToken.takeIf { it.isNotBlank() })
            }
        }

    /**
     * Shows each source's popular models (the home feed shown with an empty search bar).
     * Sources that fail or return nothing are hidden, same as empty searches.
     */
    fun loadHome() {
        val st = _state.value
        if (st.query.isNotBlank()) return
        val cached =
            ModelSource.entries.mapNotNull { src ->
                resultsCache[homeKey(src)]?.let {
                    SourceSection(src, results = it, hasMore = it.isNotEmpty())
                }
            }
        if (cached.isNotEmpty()) {
            _state.value = st.copy(sections = cached, isHomeFeed = true, hasSearched = false, error = null)
            // Its check may have kept it out before, and can be passed by now.
            if (cached.none { it.source == ModelSource.CULTS3D }) loadSection(ModelSource.CULTS3D, null)
            return
        }
        if (homeLoaded) return
        homeLoaded = true
        searchGeneration++
        _state.value = st.copy(sections = emptyList(), isHomeFeed = true, hasSearched = false, error = null)
        for (src in ModelSource.entries) {
            if (src == ModelSource.THINGIVERSE && thingiverseToken.isBlank()) continue
            loadSection(src, null)
        }
    }

    /** Fills one source's section with results for [q], or its popular models when that is null. */
    private fun loadSection(
        src: ModelSource,
        q: String?,
    ) {
        val generation = searchGeneration
        updateSection(src) { SourceSection(src, loading = true) }
        scope.launch {
            val outcome: Result<List<ModelListing>> =
                try {
                    Result.success(withContext(Dispatchers.IO) { if (q == null) popularSource(src) else searchSource(src, q) })
                } catch (e: Exception) {
                    Result.failure(e)
                }
            // Kept even when the user has moved on: Cults3D can take a while, and they may come back.
            outcome.getOrNull()?.takeIf { it.isNotEmpty() }?.let {
                resultsCache[if (q == null) homeKey(src) else "${src.id}|$q"] = it
            }
            if (if (q == null) !_state.value.isHomeFeed else generation != searchGeneration) return@launch
            outcome
                .onSuccess { results ->
                    if (results.isEmpty()) {
                        updateSection(src) { null } // empty → section disappears
                    } else {
                        updateSection(src) {
                            SourceSection(src, results = results, hasMore = results.isNotEmpty())
                        }
                    }
                }.onFailure { e ->
                    android.util.Log.w("ModelBrowser", "${src.id} ${if (q == null) "popular" else "search"} failed", e)
                    // failed → section is hidden, unless the user can do something about it
                    updateSection(src) { if (e is CultsCheckNeeded) SourceSection(src, needsCheck = true) else null }
                }
        }
    }

    /** Sets [query] and immediately runs [search] (used when tapping a recent search entry). */
    fun searchQuery(query: String) {
        val q = query.trim()
        if (q.isEmpty()) return
        setQuery(q)
        search()
    }

    fun removeSearchHistory(query: String) {
        val updated = SearchHistory.remove(_state.value.searchHistory, query)
        _state.value = _state.value.copy(searchHistory = updated)
        persistSearchHistory(updated)
    }

    fun clearSearchHistory() {
        if (_state.value.searchHistory.isEmpty()) return
        _state.value = _state.value.copy(searchHistory = emptyList())
        prefs.edit().remove(SearchHistory.PREFS_KEY).apply()
    }

    private fun persistSearchHistory(history: List<String>) {
        if (history.isEmpty()) {
            prefs.edit().remove(SearchHistory.PREFS_KEY).apply()
        } else {
            prefs.edit().putString(SearchHistory.PREFS_KEY, SearchHistory.encode(history)).apply()
        }
    }

    /** Searches every source in parallel; each completes into its own section. */
    fun search() {
        val st = _state.value
        val q = st.query.trim()
        if (q.isEmpty()) return
        val updatedHistory = SearchHistory.record(st.searchHistory, q)
        persistSearchHistory(updatedHistory)
        searchGeneration++
        EventNotifier.trackEvent("model_search", mapOf("sources" to "all", "query" to q))
        // Cached results show instantly; the rest stream in as they arrive.
        val cached =
            ModelSource.entries.mapNotNull { src ->
                resultsCache["${src.id}|$q"]?.let {
                    SourceSection(src, results = it, hasMore = it.isNotEmpty())
                }
            }
        _state.value =
            st.copy(
                searchHistory = updatedHistory,
                sections = cached,
                hasSearched = true,
                isHomeFeed = false,
                error = null,
            )
        for (src in ModelSource.entries) {
            if (src == ModelSource.THINGIVERSE && thingiverseToken.isBlank()) continue
            if (cached.any { it.source == src }) continue
            loadSection(src, q)
        }
    }

    /** Fetches the next results page for a section and appends it (scroll pagination). */
    fun loadMore(source: ModelSource) {
        val st = _state.value
        val section = st.sections.firstOrNull { it.source == source } ?: return
        if (section.loading || section.loadingMore || !section.hasMore) return
        val generation = searchGeneration
        val page = section.page + 1
        val q = st.query.trim()
        val home = st.isHomeFeed
        updateSection(source) { it?.copy(loadingMore = true) }
        scope.launch {
            val outcome: Result<List<ModelListing>> =
                try {
                    Result.success(
                        withContext(Dispatchers.IO) {
                            if (home) popularSource(source, page) else searchSource(source, q, page)
                        },
                    )
                } catch (e: Exception) {
                    Result.failure(e)
                }
            if (generation != searchGeneration) return@launch
            if (outcome.exceptionOrNull() is CultsCheckNeeded) {
                updateSection(source) { it?.copy(loadingMore = false) }
                askCultsCheck { loadMore(source) }
                return@launch
            }
            updateSection(source) { cur ->
                cur ?: return@updateSection null
                val more = outcome.getOrNull()
                val merged =
                    if (more == null) {
                        cur.results
                    } else {
                        cur.results + more.filter { n -> cur.results.none { it.id == n.id } }
                    }
                when {
                    more.isNullOrEmpty() || merged.size == cur.results.size -> {
                        // Empty, failed, or a repeat of page 1 (sources whose API
                        // ignores paging): stop, don't spin forever.
                        cur.copy(loadingMore = false, hasMore = false)
                    }

                    else -> {
                        cur.copy(results = merged, page = page, loadingMore = false)
                    }
                }
            }
        }
    }

    /** Replaces, inserts (in fixed [ModelSource] order) or removes (transform → null) a section. */
    private fun updateSection(
        source: ModelSource,
        transform: (SourceSection?) -> SourceSection?,
    ) {
        val current = _state.value.sections.toMutableList()
        val idx = current.indexOfFirst { it.source == source }
        val updated = transform(current.getOrNull(idx))
        if (idx >= 0) current.removeAt(idx)
        if (updated != null) current.add(updated)
        current.sortBy { it.source.ordinal }
        _state.value = _state.value.copy(sections = current)
    }

    fun openDetail(listing: ModelListing) {
        val gen = ++detailGeneration
        _state.update {
            it.copy(
                detail = null,
                loadingDetail = true,
                error = null,
                commentsLoading = false,
                commentsLoadingMore = false,
                commentsExhausted = "${listing.source}|${listing.id}" in commentThreadsComplete,
                commentsMoreError = null,
            )
        }
        EventNotifier.trackEvent("model_detail_opened", mapOf("source" to listing.source, "name" to listing.name))
        scope.launch {
            try {
                val detail =
                    withContext(Dispatchers.IO) {
                        when (listing.source) {
                            ModelSource.PRINTABLES.id -> PrintablesApi.detail(listing)
                            ModelSource.NEXPRINT.id -> NexprintApi.detail(listing, cloudTokenProvider())
                            ModelSource.MAKERWORLD.id -> MakerworldApi.detail(listing, bambuToken)
                            ModelSource.PRINTPAL.id -> PrintpalApi.detail(listing)
                            ModelSource.CULTS3D.id -> onCults { Cults3dApi.detail(it, listing) }
                            else -> ThingiverseApi.detail(listing, thingiverseToken)
                        }
                    }
                if (gen != detailGeneration) return@launch
                _state.update { it.copy(detail = detail, loadingDetail = false) }
                loadComments(detail.listing)
            } catch (e: CultsCheckNeeded) {
                if (gen != detailGeneration) return@launch
                _state.update { it.copy(loadingDetail = false) }
                askCultsCheck { openDetail(listing) }
            } catch (e: Exception) {
                if (gen != detailGeneration) return@launch
                _state.update { it.copy(loadingDetail = false, error = readable(e)) }
            }
        }
    }

    /**
     * Where a model's comments come from, or null when the source has no comment API.
     * Only Printables paginates (`comments(limit:, offset:)`); MakerWorld, Thingiverse
     * and Nexprint answer the whole thread in one body, so their offset and limit are
     * ignored (MakerWorld's endpoint has no working offset — see its commentsPage).
     * Only Thingiverse needs a token.
     */
    private fun commentFetcher(listing: ModelListing): ((offset: Int, limit: Int) -> CommentPage)? =
        when (listing.source) {
            ModelSource.PRINTABLES.id -> {
                { offset, limit -> PrintablesApi.commentsPage(listing, offset, limit) }
            }

            ModelSource.MAKERWORLD.id -> {
                { _, _ -> MakerworldApi.commentsPage(listing) }
            }

            ModelSource.NEXPRINT.id -> {
                { _, _ -> NexprintApi.flatComments(listing, cloudTokenProvider()) }
            }

            ModelSource.THINGIVERSE.id -> {
                if (thingiverseToken.isBlank()) {
                    null
                } else {
                    { _, _ -> ThingiverseApi.flatComments(listing, thingiverseToken) }
                }
            }

            else -> {
                null
            }
        }

    /**
     * Fetches the first comments page of [listing] right after the detail is on screen,
     * so the extra request never delays the page itself. The rest is fetched by
     * [loadMoreComments], and every row is cached per source|id.
     */

    /**
     * Shows the comments of [listing]: the cached ones, or else its first page. A failed fetch is remembered as
     * [BrowseState.commentsMoreError] instead of being swallowed, so the section can say
     * the truth rather than claiming a model with 400 comments has none.
     */
    fun loadComments(listing: ModelListing) {
        val fetcher = commentFetcher(listing) ?: return
        val key = "${listing.source}|${listing.id}"
        if (key in commentsCache) {
            showComments(key)
            return
        }
        _state.update { it.copy(commentsLoading = true, commentsMoreError = null) }
        if (key == commentsFetching) return
        commentsFetching = key
        scope.launch {
            val page = runCatching { withContext(Dispatchers.IO) { fetcher(0, commentsPageSize) } }
            android.util.Log.i(
                "ModelBrowser",
                "comments first page $key -> " +
                    page.getOrNull()?.let { "${it.rows.size} rows next=${it.nextOffset} total=${it.total}" }
                    ?: "failed ${page.exceptionOrNull()}",
            )
            if (commentsFetching == key) {
                commentsFetching = null
                _state.update { it.copy(commentsLoading = false) }
            }
            if (page.isFailure) {
                _state.update { st ->
                    if (st.detail?.let { "${it.listing.source}|${it.listing.id}" == key } == true) {
                        st.copy(commentsMoreError = page.exceptionOrNull()?.message)
                    } else {
                        st
                    }
                }
            } else {
                saveComments(key, page.getOrThrow())
            }
        }
    }

    /** Fetches the next comments page of the open model and appends it. */
    fun loadMoreComments() {
        val st = _state.value
        val detail = st.detail ?: return
        if (st.commentsLoadingMore) return
        val fetcher = commentFetcher(detail.listing) ?: return
        val key = "${detail.listing.source}|${detail.listing.id}"
        val cached = commentsCache[key]
        if (cached == null) {
            android.util.Log.i("ModelBrowser", "comments more: nothing cached for $key — refetching first page")
            loadComments(detail.listing) // nothing cached — that is what a retry means
            return
        }
        val known = detail.commentsTotal ?: 0
        if (known > 0 && cached.size >= known) {
            android.util.Log.i("ModelBrowser", "comments more: $key cached ${cached.size} >= known $known — exhausted")
            commentThreadsComplete += key
            _state.value = st.copy(commentsExhausted = true)
            return // nothing left to ask for
        }
        _state.value = st.copy(commentsLoadingMore = true, commentsMoreError = null)
        scope.launch {
            val askOffset = commentsOffsets[key] ?: cached.size
            val page = runCatching { withContext(Dispatchers.IO) { fetcher(askOffset, commentsPageSize) } }
            val fresh = page.getOrNull()
            if (fresh != null) {
                val knownIds = cached.mapTo(HashSet()) { it.first.id }
                val added = cached.addAll(fresh.rows.filterNot { it.first.id in knownIds })
                fresh.nextOffset?.let { commentsOffsets[key] = it }
                // A page that adds nothing ends the thread — the source has served fewer
                // rows than its own count (deleted comments stay counted, MakerWorld's
                // pool stops below its header number), so no further page exists.
                if (!added) commentThreadsComplete += key
                android.util.Log.i(
                    "ModelBrowser",
                    "comments more $key offset=$askOffset -> ${fresh.rows.size} rows, $added new, " +
                        "cache=${cached.size} threads=${threadComments(cached).size}",
                )
            } else {
                android.util.Log.i("ModelBrowser", "comments more $key offset=$askOffset failed: ${page.exceptionOrNull()}")
            }
            _state.update { st ->
                val open = st.detail?.takeIf { "${it.listing.source}|${it.listing.id}" == key }
                st.copy(
                    commentsLoadingMore = false,
                    commentsExhausted = key in commentThreadsComplete,
                    commentsMoreError = page.exceptionOrNull()?.message,
                    detail =
                        open?.copy(
                            comments = threadComments(cached),
                            commentsTotal = page.getOrNull()?.total ?: open.commentsTotal,
                        ) ?: st.detail,
                )
            }
        }
    }

    /** Caches comment rows and shows them if their model is still open. */
    private fun saveComments(
        key: String,
        page: CommentPage,
    ) {
        commentsCache[key] = page.rows.toMutableList()
        page.nextOffset?.let { commentsOffsets[key] = it }
        page.total?.takeIf { it > 0 }?.let { commentsTotals[key] = it }
        showComments(key)
    }

    /** Puts the cached comments of [key] on the open detail, which starts without any each time it is opened. */
    private fun showComments(key: String) {
        val rows = commentsCache[key] ?: return
        _state.update { st ->
            val detail = st.detail ?: return@update st
            if ("${detail.listing.source}|${detail.listing.id}" != key) return@update st
            val total = commentsTotals[key] ?: detail.commentsTotal ?: rows.size
            if (rows.isEmpty() || rows.size >= total) {
                commentThreadsComplete += key
            }
            st.copy(
                commentsExhausted = key in commentThreadsComplete,
                commentsMoreError = null,
                detail = detail.copy(comments = threadComments(rows), commentsTotal = total),
            )
        }
    }

    /** Stable library key for a file: the name alone, so the star is shared everywhere the
     * file shows (browse detail, home preview) and matches already-stored favorites. */
    fun favoriteKey(file: ModelFile): String = "file|${file.name}"

    /**
     * "Keep in My models": download the file and copy it into private storage
     * so it survives cache eviction, with a thumbnail for the library screen.
     */
    fun favoriteFile(
        detail: ModelDetail,
        file: ModelFile,
        onDone: (Boolean) -> Unit,
    ) {
        val key = favoriteKey(file)
        if (favorites.isFavorited(key)) {
            onDone(true)
            return
        }
        if (_state.value.favoritingFile != null) return
        _state.update { it.copy(favoritingFile = file.name, downloadProgress = 0, error = null) }
        scope.launch {
            try {
                val path = fetchModel(file)
                // A ZIP is already unpacked here, so the kept copy is named after what is in it.
                val name = File(path).name
                val entry = favorites.add(File(path), name, detail.listing.source, key, detail.listing.id)
                File(path).delete()
                favorites.setThumb(entry, detail.listing.thumbnailUrl ?: detail.images.firstOrNull())
                android.util.Log.i("ModelBrowser", "favorited ${file.name} (${entry.path})")
                _state.update { it.copy(favoritingFile = null) }
                onDone(true)
            } catch (e: CultsCheckNeeded) {
                _state.update { it.copy(favoritingFile = null) }
                askCultsCheck { favoriteFile(detail, file, onDone) }
            } catch (e: MakerworldCheckNeeded) {
                _state.update { it.copy(favoritingFile = null) }
                askMakerworldCheck(file) { favoriteFile(detail, it, onDone) }
            } catch (e: SeveralModels) {
                _state.update { it.copy(favoritingFile = null) }
                showZipModels(e)
            } catch (e: Exception) {
                if (e is CultsSignedOut) cultsSignedOut()
                android.util.Log.w("ModelBrowser", "favorite failed", e)
                _state.update { it.copy(favoritingFile = null, error = readable(e)) }
                onDone(false)
            }
        }
    }

    fun unfavoriteFile(key: String) {
        favorites.entries.value
            .firstOrNull { it.key == key }
            ?.let { favorites.remove(it.id) }
    }

    fun closeDetail() {
        detailGeneration++
        makerworldCheckCancelled()
        _state.update { it.copy(detail = null, loadingDetail = false) }
    }

    fun download(
        file: ModelFile,
        onDone: (String) -> Unit,
    ) {
        android.util.Log.i("ModelBrowser", "download tapped: ${file.name} busy=${_state.value.downloadingFile}")
        if (_state.value.downloadingFile != null) return
        val provider = modelProviderIdFor(file.url, _state.value.detail?.listing?.source)
        _state.update { it.copy(downloadingFile = file.name, downloadProgress = 0, error = null) }
        scope.launch {
            try {
                val path = fetchModel(file)
                EventNotifier.trackEvent(
                    "model_downloaded",
                    mapOf("source" to provider),
                )
                _state.update { it.copy(downloadingFile = null, downloadProgress = 100) }
                onDone(path)
            } catch (e: kotlinx.coroutines.CancellationException) {
                _state.update { it.copy(downloadingFile = null, downloadProgress = 0) }
                throw e
            } catch (e: CultsCheckNeeded) {
                _state.update { it.copy(downloadingFile = null, downloadProgress = 0) }
                askCultsCheck { download(file, onDone) }
            } catch (e: MakerworldCheckNeeded) {
                _state.update { it.copy(downloadingFile = null, downloadProgress = 0) }
                askMakerworldCheck(file) { download(it, onDone) }
            } catch (e: SeveralModels) {
                _state.update { it.copy(downloadingFile = null, downloadProgress = 0) }
                showZipModels(e)
            } catch (e: Exception) {
                if (e is CultsSignedOut) cultsSignedOut()
                val msg = readable(e)
                android.util.Log.w("ModelBrowser", "download failed: $msg", e)
                EventNotifier.trackError(
                    "model_download_failed",
                    null,
                    mapOf("source" to provider, "message" to msg),
                )
                _state.update {
                    it.copy(
                        downloadingFile = null,
                        downloadProgress = 0,
                        error = msg,
                        // Token expired: show the MakerWorld sign-in card again.
                        bambuSignedIn =
                            it.bambuSignedIn &&
                                !(
                                    file.url.startsWith("makerworld://") &&
                                        (msg.contains("Sign in") || msg == AppStrings.get(R.string.cl_mw_sign_in_to_download))
                                ),
                    )
                }
            }
        }
    }

    /**
     * Prusa Account access tokens are short-lived, so a download (the one call that needs the bearer)
     * refreshes an expired one first. Blocking; [resolveUrl] runs off the main thread. When the refresh
     * token is gone or refused, the account is dropped so the model sheet asks for it again.
     */
    private fun printablesEnsureFreshToken(): Unit =
        synchronized(printablesAuth) {
            val stored = printablesAuth.stored ?: return
            // A blank API token with a stored sign-in means a browse call was refused it and could not renew it.
            if (!stored.isExpired(System.currentTimeMillis()) && PrintablesApi.accessToken.isNotBlank()) return
            val fresh = runCatching { printablesAuth.refresh() }.getOrNull()
            if (fresh == null) {
                printablesAdopt(null)
                throw IOException(AppStrings.get(R.string.cl_printables_sign_in_expired))
            }
            PrintablesApi.accessToken = fresh.accessToken
        }

    /**
     * [PrintablesApi.onTokenRejected]: the API answered 401 to [rejected]. Renew it once - the home feed
     * fires several Printables calls at once, so whoever gets the lock second just picks up the token
     * the first one minted, instead of spending the refresh token again. When renewal fails, browsing
     * carries on anonymously for this run; the stored sign-in stays, and the next download either
     * renews it or asks for a new sign-in ([printablesEnsureFreshToken]).
     */
    private fun printablesTokenRejected(rejected: String): String =
        synchronized(printablesAuth) {
            val current = PrintablesApi.accessToken
            if (current != rejected) return current
            val fresh = runCatching { printablesAuth.refresh() }.getOrNull()
            PrintablesApi.accessToken = fresh?.accessToken.orEmpty()
            android.util.Log.w("ModelBrowser", "printables token rejected; refresh ${if (fresh != null) "ok" else "failed, browsing anonymously"}")
            PrintablesApi.accessToken
        }

    /** Resolves printables:// file references to fresh https download URLs at click time. */
    private fun resolveUrl(file: ModelFile): String {
        if (file.url.startsWith("printables://")) {
            val parts = file.url.removePrefix("printables://file/").split("/")
            if (parts.size < 3) throw IOException("Bad Printables file reference.")
            printablesEnsureFreshToken()
            return PrintablesApi.downloadLink(parts[0], parts[1], parts[2])
        }
        if (file.url.startsWith("nexprint://")) {
            val parts = file.url.removePrefix("nexprint://file/").split("/")
            if (parts.size < 2) throw IOException("Bad Nexprint file reference.")
            return NexprintApi.presignedDownloadUrl(parts[0], parts[1], cloudTokenProvider())
        }
        if (file.url.startsWith("printpal://")) {
            return PrintpalApi.downloadLink(file.url.removePrefix("printpal://file/"))
        }
        if (file.url.startsWith("makerworld://")) {
            // The sub-scheme (instance/ or profile/) is part of the reference: MakerWorld moved the
            // 3mf off the profile record, so which one we hold decides which endpoint answers.
            return MakerworldApi.downloadUrl(file.url.removePrefix("makerworld://"), bambuToken)
        }
        return file.url
    }

    private fun downloadFile(file: ModelFile): String {
        val dir = File(work.dir, "downloads").apply { mkdirs() }
        val safeName = file.name.replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1F]"), "_")
        val target = File(dir, safeName)
        val url = resolveUrl(file)
        val conn = if (file.webUserAgent != null) openWithWebSession(url, file.webUserAgent) else openDownload(url)
        try {
            if (conn.responseCode !in 200..299) {
                throw IOException("HTTP ${conn.responseCode} downloading ${file.name}")
            }
            // A page instead of a file: the site wants a sign-in or a check the download can't answer.
            if (file.webUserAgent != null && conn.contentType.orEmpty().startsWith("text/html")) {
                throw IOException(AppStrings.get(R.string.cl_web_download_refused))
            }
            val total = conn.contentLength.toLong()
            conn.inputStream.use { input ->
                target.outputStream().use { output ->
                    val buf = ByteArray(64 * 1024)
                    var done = 0L
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        output.write(buf, 0, n)
                        done += n
                        if (total > 0) {
                            val pct = ((done * 100) / total).toInt()
                            if (pct != _state.value.downloadProgress) {
                                _state.update { it.copy(downloadProgress = pct) }
                            }
                        }
                    }
                }
            }
        } finally {
            conn.disconnect()
        }
        return target.absolutePath
    }

    private fun openDownload(url: String): HttpURLConnection =
        (URL(url).openConnection() as HttpURLConnection).apply {
            connectTimeout = 15_000
            readTimeout = 30_000
            instanceFollowRedirects = true
            setRequestProperty("User-Agent", USER_AGENT)
        }

    /**
     * Opens a file the in-app web page offered, as that page's own session. Redirects are followed by
     * hand because the cookies are looked up per hop: a site's session must not travel to the storage
     * host it redirects to.
     */
    private fun openWithWebSession(
        startUrl: String,
        userAgent: String,
    ): HttpURLConnection {
        var url = startUrl
        repeat(6) {
            if (!url.startsWith("https://")) throw IOException(AppStrings.get(R.string.cl_network_request_failed))
            val conn = openDownload(url)
            conn.instanceFollowRedirects = false
            conn.setRequestProperty("User-Agent", userAgent)
            android.webkit.CookieManager
                .getInstance()
                .getCookie(url)
                ?.let { conn.setRequestProperty("Cookie", it) }
            if (conn.responseCode !in 300..399) return conn
            val location = conn.getHeaderField("Location")
            conn.disconnect()
            url = URL(URL(url), location ?: throw IOException("HTTP ${conn.responseCode} without a location")).toString()
        }
        throw IOException("Too many redirects")
    }

    fun dispose() {
        bambuLoopbackServer?.close()
        bambuLoopbackServer = null
        PrintablesAuth.clearCallback()
        scope.cancel()
    }

    private fun readable(e: Exception): String =
        when {
            e is java.net.SocketTimeoutException -> AppStrings.get(R.string.cl_site_timeout)
            e is java.net.UnknownHostException -> AppStrings.get(R.string.cl_no_network)
            e is IOException -> e.message ?: AppStrings.get(R.string.cl_network_request_failed)
            else -> e.message ?: e.javaClass.simpleName
        }
}


internal fun modelProviderIdFor(
    url: String,
    fallbackSource: String? = null,
): String {
    val lower = url.lowercase()
    return when {
        lower.startsWith("makerworld://") || lower.contains("makerworld.com") || lower.contains("bambulab") || lower.contains("bblmw.com") ->
            ModelSource.MAKERWORLD.id
        lower.startsWith("printables://") || lower.contains("printables.com") ->
            ModelSource.PRINTABLES.id
        lower.startsWith("nexprint://") || lower.contains("nexprint") ->
            ModelSource.NEXPRINT.id
        lower.startsWith("printpal://") || lower.contains("printpal") ->
            ModelSource.PRINTPAL.id
        lower.startsWith(Cults3dApi.FILE_REF) || lower.contains("cults3d.com") ->
            ModelSource.CULTS3D.id
        lower.contains("thingiverse") ->
            ModelSource.THINGIVERSE.id
        !fallbackSource.isNullOrBlank() ->
            fallbackSource.lowercase()
        else -> "unknown"
    }
}

/**
 * Sites with several files per model hand them out as one plain ZIP. Returns the model inside it
 * (3MF before STL, the largest first), or [path] itself when it already is a model file.
 */
internal fun unwrapModelZip(path: String): String {
    val archive = File(path)
    val isZip = archive.inputStream().use { it.read() == 'P'.code && it.read() == 'K'.code }
    if (!isZip) return path
    java.util.zip.ZipFile(archive).use { zip ->
        val entries = zip.entries().asSequence().filter { !it.isDirectory && !it.name.contains("__MACOSX") }.toList()
        if (entries.any { it.name.endsWith(".model", ignoreCase = true) }) return path
        val inner =
            listOf(".3mf", ".stl").firstNotNullOfOrNull { ext ->
                entries.filter { it.name.endsWith(ext, ignoreCase = true) }.maxByOrNull { it.size }
            } ?: throw IOException(AppStrings.get(R.string.cl_zip_without_model))
        val name = inner.name.substringAfterLast('/').replace(Regex("[\\\\:*?\"<>|\\x00-\\x1F]"), "_")
        val out = File(archive.parentFile, name)
        zip.getInputStream(inner).use { input -> out.outputStream().use { input.copyTo(it) } }
        return out.absolutePath
    }
}

/**
 * The file called [wanted] from a site's "all files" ZIP. The names are compared by letters and digits
 * only, since sites tidy up spaces and dashes when they pack. When it is the model's [only] file, a
 * name that doesn't match is no reason to give up. A picked ZIP is unpacked in turn.
 */
internal fun extractFromModelZip(
    path: String,
    wanted: String,
    only: Boolean,
): String {
    val archive = File(path)
    val isZip = archive.inputStream().use { it.read() == 'P'.code && it.read() == 'K'.code }
    if (!isZip) {
        if (!only) throw IOException(AppStrings.get(R.string.cl_zip_without_model))
        return archive.copyTo(File(archive.parentFile, safeFileName(wanted)), overwrite = true).path
    }
    fun nameOf(entry: java.util.zip.ZipEntry) = percentDecoded(entry.name.substringAfterLast('/'))

    fun plain(name: String) = name.lowercase().filter(Char::isLetterOrDigit)
    val picked =
        java.util.zip.ZipFile(archive).use { zip ->
            val entries = zip.entries().asSequence().filter { !it.isDirectory && !it.name.contains("__MACOSX") }.toList()
            val entry =
                entries.firstOrNull { nameOf(it) == wanted }
                    ?: entries.firstOrNull { plain(nameOf(it)) == plain(wanted) }
                    ?: entries.singleOrNull { only && it.name.endsWith(".zip", ignoreCase = true) }
            if (entry == null) {
                null
            } else {
                val out = File(archive.parentFile, safeFileName(nameOf(entry)))
                zip.getInputStream(entry).use { input -> out.outputStream().use { input.copyTo(it) } }
                out
            }
        }
    if (picked == null && !only) throw IOException(AppStrings.get(R.string.cl_zip_without_model))
    return unwrapModelZip((picked ?: archive).path)
}

/** "di%C5%9Fi.stl" as "dişi.stl": Cults encodes some names, also inside its ZIPs. */
internal fun percentDecoded(name: String): String =
    runCatching { java.net.URLDecoder.decode(name.replace("+", "%2B"), "UTF-8") }.getOrDefault(name)

private fun safeFileName(name: String): String = name.replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1F]"), "_")

private const val KEY_CULTS_SIGNED_IN = "cults_signed_in"
private const val KEY_CULTS_EMAIL = "cults_email"
