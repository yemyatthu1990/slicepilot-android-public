package world.yemyat.slicepilot.ui

import androidx.compose.animation.fadeIn
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.core.graphics.drawable.toBitmap
import kotlinx.coroutines.delay
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.ui.components.SpiritedBackground

/** As big as Android 12+ draws it on the system's own splash screen, so the icon stays put. */
private val IconSize = 160.dp

/** Most starts are through before this; only a long one says what it is doing. */
private const val EXPLAIN_AFTER_MS = 700L

/** What the app shows while the slicer engine loads the printer profiles. */
@Composable
fun StartScreen(darkTheme: Boolean) {
    val context = LocalContext.current
    val iconPx = with(LocalDensity.current) { IconSize.roundToPx() }
    val icon =
        remember(iconPx) {
            context.packageManager
                .getApplicationIcon(context.packageName)
                .toBitmap(iconPx, iconPx)
                .asImageBitmap()
        }
    var takesLong by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        delay(EXPLAIN_AFTER_MS)
        takesLong = true
    }
    Box(Modifier.fillMaxSize()) {
        SpiritedBackground(Modifier.fillMaxSize(), darkTheme = darkTheme, animate = false)
        Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
            Spacer(Modifier.weight(1f))
            Image(icon, contentDescription = null, modifier = Modifier.size(IconSize))
            Box(Modifier.weight(1f).padding(start = 24.dp, top = 24.dp, end = 24.dp)) {
                androidx.compose.animation.AnimatedVisibility(takesLong, enter = fadeIn()) {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 3.dp)
                        Text(
                            stringResource(R.string.sys_loading_profiles),
                            style = MaterialTheme.typography.bodyMedium,
                            textAlign = TextAlign.Center,
                        )
                    }
                }
            }
        }
    }
}
