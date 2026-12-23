package world.yemyat.slicepilot.ui

import android.annotation.SuppressLint
import android.util.Log
import android.webkit.CookieManager
import android.webkit.URLUtil
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.compose.BackHandler
import androidx.browser.customtabs.CustomTabsIntent
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.repo.Cults3dApi
import world.yemyat.slicepilot.repo.CultsWeb
import world.yemyat.slicepilot.repo.ModelFile
import world.yemyat.slicepilot.ui.theme.*

private const val TAG = "Cults3dWeb"

/** Sign-in providers that refuse to run inside a web view. */
private val SOCIAL_SIGN_IN_HOSTS = listOf("accounts.google.com", "facebook.com", "appleid.apple.com")

/**
 * A page of cults3d.com, for the two things the app can't do for the user: buying or fetching a paid
 * creation, and Cults' "are you human" check, where [onCheckPassed] runs as soon as the real page is
 * there. On a creation's page the user signs in and taps the site's download button, and the file it
 * offers is passed to [onFile] instead of the system download manager. The session lives in the app's
 * cookie store, so the next model needs no sign-in. The only script added is the one that hides the
 * ads, and no credential is read.
 */
@SuppressLint("SetJavaScriptEnabled")
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun Cults3dWebScreen(
    title: String,
    url: String,
    /** Download progress in percent while the picked file is being fetched, else null. */
    downloadProgress: Int?,
    error: String?,
    onFile: (ModelFile) -> Unit,
    onBack: () -> Unit,
    onCheckPassed: (() -> Unit)? = null,
) {
    var pageProgress by remember { mutableIntStateOf(0) }
    var socialBlocked by remember { mutableStateOf(false) }
    val webView = remember { mutableStateOf<WebView?>(null) }
    val fileRef = rememberUpdatedState(onFile)
    val passedRef = rememberUpdatedState(onCheckPassed)
    var checkPassed by remember { mutableStateOf(false) }

    BackHandler {
        val w = webView.value
        if (w != null && w.canGoBack()) w.goBack() else onBack()
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, stringResource(R.string.back))
                    }
                },
            )
        },
    ) { padding ->
        Column(Modifier.padding(padding).fillMaxSize()) {
            val shownProgress = downloadProgress ?: pageProgress.takeIf { it in 1..99 }
            if (shownProgress != null) {
                LinearProgressIndicator(
                    progress = { shownProgress / 100f },
                    modifier = Modifier.fillMaxWidth().height(3.dp),
                )
            }
            val failed = downloadProgress == null && (error != null || socialBlocked)
            Text(
                text =
                    when {
                        downloadProgress != null -> stringResource(R.string.br_downloading_percent, downloadProgress)
                        error != null -> error
                        socialBlocked -> stringResource(R.string.br_cults_social_blocked)
                        onCheckPassed != null -> stringResource(R.string.br_cults_check_hint)
                        else -> stringResource(R.string.br_cults_hint)
                    },
                fontSize = 12.sp,
                color = if (failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = Space.md, vertical = 6.dp),
            )
            AndroidView(
                factory = { ctx ->
                    WebView(ctx).apply {
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccess = false
                        settings.allowContentAccess = false
                        CookieManager.getInstance().setAcceptCookie(true)
                        setDownloadListener { dlUrl, userAgent, contentDisposition, mimeType, _ ->
                            val name = URLUtil.guessFileName(dlUrl, contentDisposition, mimeType)
                            Log.i(TAG, "download offered: $name ($mimeType) from ${hostOf(dlUrl)}")
                            if (dlUrl.startsWith("https://")) {
                                CookieManager.getInstance().flush()
                                fileRef.value(ModelFile(name = name, url = dlUrl, sizeBytes = null, webUserAgent = userAgent))
                            }
                        }
                        webChromeClient =
                            object : WebChromeClient() {
                                override fun onProgressChanged(
                                    view: WebView,
                                    newProgress: Int,
                                ) {
                                    pageProgress = newProgress
                                }
                            }
                        webViewClient =
                            object : WebViewClient() {
                                override fun shouldInterceptRequest(
                                    view: WebView,
                                    request: WebResourceRequest,
                                ): WebResourceResponse? = CultsWeb.blockedAd(request.url?.toString())

                                override fun onPageCommitVisible(
                                    view: WebView,
                                    url: String?,
                                ) {
                                    // The check has no ads, and it should find the page as Cults sent it.
                                    if (passedRef.value != null || !Cults3dApi.isCultsUrl(url)) return
                                    view.evaluateJavascript(CultsWeb.HIDE_AD_BOXES, null)
                                }

                                override fun onPageFinished(
                                    view: WebView,
                                    url: String?,
                                ) {
                                    if (passedRef.value == null || !Cults3dApi.isCultsUrl(url)) return
                                    view.evaluateJavascript(CultsWeb.PAGE_READY) { ready ->
                                        if (ready == "true" && !checkPassed) {
                                            checkPassed = true
                                            passedRef.value?.invoke()
                                        }
                                    }
                                }

                                // Also runs for the site's script-driven page changes, which load nothing.
                                override fun doUpdateVisitedHistory(
                                    view: WebView,
                                    url: String?,
                                    isReload: Boolean,
                                ) {
                                    socialBlocked = false
                                }

                                override fun shouldOverrideUrlLoading(
                                    view: WebView,
                                    request: WebResourceRequest,
                                ): Boolean {
                                    val target = request.url?.toString().orEmpty()
                                    if (!request.isForMainFrame || Cults3dApi.isCultsUrl(target)) {
                                        socialBlocked = false
                                        return false
                                    }
                                    val host = hostOf(target)
                                    if (SOCIAL_SIGN_IN_HOSTS.any { host == it || host.endsWith(".$it") }) {
                                        socialBlocked = true
                                        return true
                                    }
                                    if (!target.startsWith("https://")) return true
                                    // A redirect is the site sending the browser to a file host; a tap on
                                    // an outside link is the user leaving Cults.
                                    if (request.isRedirect) return false
                                    runCatching { CustomTabsIntent.Builder().build().launchUrl(ctx, request.url) }
                                    return true
                                }
                            }
                        webView.value = this
                        if (Cults3dApi.isCultsUrl(url)) loadUrl(url)
                    }
                },
                onRelease = {
                    webView.value = null
                    it.destroy()
                },
                modifier = Modifier.fillMaxSize(),
            )
        }
    }
}

private fun hostOf(url: String): String =
    runCatching { java.net.URI(url).host }.getOrNull().orEmpty().lowercase()
