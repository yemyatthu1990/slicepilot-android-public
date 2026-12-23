package world.yemyat.slicepilot.ui

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.os.SystemClock
import android.util.Log
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.repo.Cults3dApi
import world.yemyat.slicepilot.repo.CultsWeb

/**
 * Signs in to Cults3D with Google. Cults runs that sign-in on its own site and hands the app nothing
 * (no redirect to an app, no token), so a browser tab would keep the session to itself: it has to
 * happen in a web view, whose cookies are the session. Cults' pages on either side of Google's are
 * covered with a spinner, unless one needs the user: the human check, or the last step of a new
 * account. The title is always the host on screen, so it is clear who is asking for a password; the
 * app reads nothing from these pages.
 */
@SuppressLint("SetJavaScriptEnabled")
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CultsGoogleSignIn(
    onSignedIn: () -> Unit,
    onBack: () -> Unit,
) {
    var host by remember { mutableStateOf("cults3d.com") }
    var covered by remember { mutableStateOf(true) }
    // Set by the provider's page itself: Cults' page is gone too fast to report that its button worked.
    var left by remember { mutableStateOf(false) }
    var homeStopped by remember { mutableStateOf(false) }
    var done by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val doneRef = rememberUpdatedState(onSignedIn)

    BackHandler(onBack = onBack)

    /** What the Cults page that just loaded calls for. */
    fun onCultsPage(view: WebView) {
        val began = view.url
        val at = SystemClock.elapsedRealtime()
        // Signed in, Cults opens its home page, whose videos and scripts would hold the answer up.
        val stopped = left && !homeStopped && began?.let { HOME.matches(it) } == true
        if (stopped) {
            homeStopped = true
            view.stopLoading()
        }
        view.evaluateJavascript(if (left) SESSION_SCRIPT else START_SCRIPT) {}
        scope.launch {
            repeat(80) {
                delay(200)
                // Moved on to another page, which gets its own call.
                if (done || view.url != began) return@launch
                var state = ""
                view.evaluateJavascript("window.__sp||''") { state = it.trim('"') }
                delay(50)
                // The page is asked twice, when it appears and when it has loaded; one answer is enough.
                if (done) return@launch
                when (state) {
                    "in" -> {
                        done = true
                        Log.i("CultsWeb", "back from google, signed in after ${SystemClock.elapsedRealtime() - at} ms")
                        CookieManager.getInstance().flush()
                        doneRef.value()
                        return@launch
                    }

                    "show" -> {
                        // The user is about to see a page that was stopped half-way.
                        if (stopped) view.reload() else covered = false
                        return@launch
                    }
                }
            }
            covered = false
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(host) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, stringResource(R.string.back))
                    }
                },
            )
        },
    ) { padding ->
        Box(Modifier.padding(padding).fillMaxSize()) {
            AndroidView(
                factory = { ctx ->
                    WebView(ctx).apply {
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccess = false
                        settings.allowContentAccess = false
                        CookieManager.getInstance().setAcceptCookie(true)
                        webViewClient =
                            object : WebViewClient() {
                                override fun onPageStarted(
                                    view: WebView,
                                    url: String?,
                                    favicon: Bitmap?,
                                ) {
                                    host = runCatching { java.net.URI(url).host }.getOrNull().orEmpty()
                                    covered = Cults3dApi.isCultsUrl(url)
                                    if (!covered) left = true
                                }

                                // The page's own content is enough; there is no need to wait for the rest.
                                override fun onPageCommitVisible(
                                    view: WebView,
                                    url: String?,
                                ) {
                                    if (Cults3dApi.isCultsUrl(url)) onCultsPage(view)
                                }

                                override fun onPageFinished(
                                    view: WebView,
                                    url: String?,
                                ) {
                                    if (Cults3dApi.isCultsUrl(url)) onCultsPage(view)
                                }

                                // Only what Cults' own pages ask for; the provider's page loads untouched.
                                override fun shouldInterceptRequest(
                                    view: WebView,
                                    request: WebResourceRequest,
                                ): WebResourceResponse? {
                                    val from = request.requestHeaders?.get("Referer")
                                    val extra = !request.isForMainFrame && Cults3dApi.isCultsUrl(from)
                                    return if (extra) CultsWeb.blockedExtra(request.url?.toString()) else null
                                }

                                override fun shouldOverrideUrlLoading(
                                    view: WebView,
                                    request: WebResourceRequest,
                                ): Boolean = request.isForMainFrame && request.url?.scheme != "https"
                            }
                        loadUrl(CultsWeb.LOG_IN_CHOICE_URL)
                    }
                },
                onRelease = { it.destroy() },
                modifier = Modifier.fillMaxSize(),
            )
            if (covered) {
                Box(
                    Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background),
                    contentAlignment = Alignment.Center,
                ) { CircularProgressIndicator() }
            }
        }
    }
}

/** Cults' home page in any of its languages. */
private val HOME = Regex("""https://cults3d\.com/([a-z]{2})?/?([?#].*)?""")

/** Asks Cults whether the account is signed in now; if not, the page still wants something from the user. */
private const val ASK_SESSION =
    "fetch('/en/orders',{redirect:'manual'})" +
        ".then(r=>{window.__sp=r.status===200?'in':'show'},()=>{window.__sp='show'})"

/**
 * Presses the provider's button on Cults' log-in page; without one, the account may already be signed
 * in. Runs once per page, as soon as the page's own content is there.
 */
private const val START_SCRIPT =
    "if(window.__sp===undefined){window.__sp='';const go=()=>{" +
        "const f=document.querySelector('form[action=\"/users/auth/google\"]');" +
        "if(f)f.submit();else{$ASK_SESSION}};" +
        "document.readyState==='loading'?document.addEventListener('DOMContentLoaded',go):go()}"

private const val SESSION_SCRIPT = "if(window.__sp===undefined){window.__sp='';$ASK_SESSION}"
