package world.yemyat.slicepilot.ui

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.compose.BackHandler
import androidx.browser.customtabs.CustomTabsIntent
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Logout
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.CloudDownload
import androidx.compose.material3.CircularProgressIndicator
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
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import org.json.JSONObject
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.repo.OrcaCloud

/** Brings the profiles over from Orca Cloud, or signs in to it first. */
@Composable
fun OrcaCloudRow(vm: AppViewModel) {
    val account by vm.orcaCloudAccount.collectAsStateWithLifecycle()
    val busy by vm.orcaCloudBusy.collectAsStateWithLifecycle()
    val importing by vm.importingProfiles.collectAsStateWithLifecycle()
    val error by vm.orcaCloudError.collectAsStateWithLifecycle()
    val attempt by vm.orcaCloudAttempt.collectAsStateWithLifecycle()
    val scheme = MaterialTheme.colorScheme
    val name = account

    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .clickable(enabled = !busy && !importing) {
                    if (name == null) vm.orcaCloudOpenSignIn() else vm.orcaCloudUpdate()
                }.padding(vertical = 10.dp, horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (busy) {
            CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.dp)
        } else {
            Icon(Icons.Filled.CloudDownload, contentDescription = null, tint = scheme.primary, modifier = Modifier.size(22.dp))
        }
        Column(modifier = Modifier.weight(1f)) {
            Text(
                stringResource(if (name == null) R.string.oc_get_profiles else R.string.oc_update_profiles),
                fontSize = 14.sp,
                fontWeight = FontWeight.SemiBold,
                color = scheme.primary,
            )
            Text(
                when {
                    name == null -> stringResource(R.string.oc_sign_in_hint)
                    name.isBlank() -> stringResource(R.string.oc_signed_in)
                    else -> stringResource(R.string.oc_signed_in_as, name)
                },
                fontSize = 12.sp,
                color = scheme.onSurfaceVariant,
            )
            error?.let { Text(it, fontSize = 12.sp, color = scheme.error, modifier = Modifier.padding(top = 4.dp)) }
        }
        if (name != null) {
            IconButton(onClick = vm::orcaCloudSignOut, enabled = !busy, modifier = Modifier.size(36.dp)) {
                Icon(
                    Icons.AutoMirrored.Filled.Logout,
                    contentDescription = stringResource(R.string.sign_out),
                    tint = scheme.onSurfaceVariant,
                    modifier = Modifier.size(20.dp),
                )
            }
        }
    }

    if (attempt != null) OrcaCloudSignInPage(vm)
}

/** What Orca's login page calls as `window.wx.postMessage(…)`, like in OrcaSlicer. */
private class OrcaLoginBridge(
    private val onMessage: (String) -> Unit,
) {
    @JavascriptInterface
    fun postMessage(message: String) = onMessage(message)
}

@OptIn(ExperimentalMaterial3Api::class)
@SuppressLint("SetJavaScriptEnabled")
@Composable
private fun OrcaCloudSignInPage(vm: AppViewModel) {
    val context = LocalContext.current
    var progress by remember { mutableIntStateOf(0) }

    Dialog(
        onDismissRequest = vm::orcaCloudCloseSignIn,
        properties =
            DialogProperties(usePlatformDefaultWidth = false, dismissOnClickOutside = false, decorFitsSystemWindows = false),
    ) {
        FullScreenWindow(darkIcons = MaterialTheme.colorScheme.background.luminance() > 0.5f)
        BackHandler(onBack = vm::orcaCloudCloseSignIn)
        Scaffold(
            topBar = {
                TopAppBar(
                    title = { Text("Orca Cloud", fontSize = 17.sp, fontWeight = FontWeight.SemiBold) },
                    navigationIcon = {
                        IconButton(onClick = vm::orcaCloudCloseSignIn) {
                            Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.close))
                        }
                    },
                )
            },
        ) { padding ->
            Column(Modifier.padding(padding).consumeWindowInsets(padding).fillMaxSize().imePadding()) {
                if (progress in 1..99) {
                    LinearProgressIndicator(
                        progress = { progress / 100f },
                        modifier = Modifier.fillMaxWidth().height(3.dp),
                    )
                }
                AndroidView(
                    factory = { ctx ->
                        WebView(ctx).apply {
                            // Without it, the page takes its height for 0 and its terms have no room.
                            layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
                            settings.javaScriptEnabled = true
                            settings.domStorageEnabled = true
                            settings.allowFileAccess = false
                            settings.allowContentAccess = false
                            addJavascriptInterface(
                                OrcaLoginBridge { message ->
                                    post {
                                        if (OrcaCloud.isLoginPage(url)) answer(vm, context, this, message)
                                    }
                                },
                                "wx",
                            )
                            webChromeClient =
                                object : WebChromeClient() {
                                    override fun onProgressChanged(
                                        view: WebView,
                                        newProgress: Int,
                                    ) {
                                        progress = newProgress
                                    }
                                }
                            webViewClient =
                                object : WebViewClient() {
                                    // Nothing but Orca's own page belongs in here, next to the bridge. Its links, like
                                    // the terms, open in the browser.
                                    override fun shouldOverrideUrlLoading(
                                        view: WebView,
                                        request: WebResourceRequest,
                                    ): Boolean {
                                        if (!request.isForMainFrame || OrcaCloud.isLoginPage(request.url.toString())) return false
                                        if (request.hasGesture() && request.url.scheme == "https") {
                                            runCatching { CustomTabsIntent.Builder().build().launchUrl(context, request.url) }
                                        }
                                        return true
                                    }

                                    override fun onPageStarted(
                                        view: WebView,
                                        url: String?,
                                        favicon: Bitmap?,
                                    ) {
                                        if (!OrcaCloud.isLoginPage(url)) view.stopLoading()
                                    }
                                }
                            loadUrl(OrcaCloud.LOGIN_URL)
                        }
                    },
                    // The page keeps its own copy of the sign-in, which would outlive a sign-out in the app.
                    onRelease = { view ->
                        WebStorage.getInstance().deleteOrigin("https://cloud.orcaslicer.com")
                        view.destroy()
                    },
                    modifier = Modifier.fillMaxSize(),
                )
            }
        }
    }
}

private fun answer(
    vm: AppViewModel,
    context: android.content.Context,
    view: WebView,
    message: String,
) {
    val json = runCatching { JSONObject(message) }.getOrNull() ?: return
    val data = json.optJSONObject("data") ?: JSONObject()
    when (json.optString("command")) {
        "get_login_cmd" ->
            vm.orcaCloudLoginConfig()?.let { view.evaluateJavascript("window.postMessage($it, window.location.origin)", null) }
        "thirdparty_login" ->
            data.optString("url").takeIf(OrcaCloud::isBrowserSignIn)?.let { vm.orcaCloudOpenBrowser(context, it) }
        "user_login" -> vm.orcaCloudPageSignedIn(data)
    }
}
