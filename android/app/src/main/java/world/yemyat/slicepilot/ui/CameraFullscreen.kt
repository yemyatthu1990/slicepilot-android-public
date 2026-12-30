package world.yemyat.slicepilot.ui

import android.view.OrientationEventListener
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import world.yemyat.slicepilot.R

/** From this width on, Android 16 ignores an app that asks for an orientation. */
private const val LARGE_SCREEN_DP = 600

/** How far the camera page is turned inside an upright window, clockwise. */
internal enum class PageTurn(val degrees: Float) {
    None(0f),
    Clockwise(90f),
    CounterClockwise(-90f),
}

/** Only a phone held upright gets a turned page: a tablet has room for the picture either way up, and in split
 *  screen the other app would stay upright. [side] is the way the phone was last laid on its side. */
internal fun pageTurn(
    upright: Boolean,
    smallestWidthDp: Int,
    splitScreen: Boolean,
    side: PageTurn,
): PageTurn = if (upright && !splitScreen && smallestWidthDp < LARGE_SCREEN_DP) side else PageTurn.None

/** The side that puts the page the right way up for a phone turned [angle] degrees clockwise, or [last] while it
 *  is held upright or lies flat. */
internal fun sideFor(
    angle: Int,
    last: PageTurn,
): PageTurn =
    when (angle) {
        in 45..135 -> PageTurn.CounterClockwise
        in 225..315 -> PageTurn.Clockwise
        else -> last
    }

/** The window's [left], [top], [right] and [bottom] margins as the turned page sees them, in the same order. */
internal fun PageTurn.margins(
    left: Int,
    top: Int,
    right: Int,
    bottom: Int,
): List<Int> =
    when (this) {
        PageTurn.None -> listOf(left, top, right, bottom)
        PageTurn.Clockwise -> listOf(top, right, bottom, left)
        PageTurn.CounterClockwise -> listOf(bottom, left, top, right)
    }

/** Lays the page out for the turned window, then turns it. */
private fun Modifier.turned(turn: PageTurn): Modifier =
    layout { measurable, constraints ->
        val width = constraints.maxWidth
        val height = constraints.maxHeight
        val page =
            measurable.measure(
                if (turn == PageTurn.None) Constraints.fixed(width, height) else Constraints.fixed(height, width),
            )
        layout(width, height) {
            page.placeWithLayer((width - page.width) / 2, (height - page.height) / 2) { rotationZ = turn.degrees }
        }
    }

/**
 * The full-screen camera route (Screen.CameraFull): the picture alone, across the long side of the phone, with
 * the system bars hidden until the route closes.
 *
 * The page is turned here, not the activity: Android 16 ignores setRequestedOrientation on tablets and foldables,
 * and Google Play reports apps that call it.
 */
@Composable
fun CameraFullscreen(
    vm: AppViewModel,
    onClose: () -> Unit,
) {
    val view = LocalView.current
    val activity = remember(view) { view.context.findActivity() }
    DisposableEffect(view) {
        val window = activity?.window
        val controller = window?.let { WindowCompat.getInsetsController(it, it.decorView) }
        val previousBehavior = controller?.systemBarsBehavior
        controller?.apply {
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            hide(WindowInsetsCompat.Type.systemBars())
        }
        onDispose {
            controller?.apply {
                previousBehavior?.let { systemBarsBehavior = it }
                show(WindowInsetsCompat.Type.systemBars())
            }
            window?.decorView?.let { decor ->
                ViewCompat.requestApplyInsets(decor)
                decor.post { ViewCompat.requestApplyInsets(decor) }
            }
        }
    }

    var side by remember { mutableStateOf(PageTurn.Clockwise) }
    DisposableEffect(view) {
        val listener =
            object : OrientationEventListener(view.context) {
                override fun onOrientationChanged(orientation: Int) {
                    side = sideFor(orientation, side)
                }
            }
        listener.enable()
        onDispose { listener.disable() }
    }

    val smallestWidthDp = LocalConfiguration.current.smallestScreenWidthDp
    BoxWithConstraints(
        Modifier
            .fillMaxSize()
            .background(Color.Black),
    ) {
        val upright = maxHeight > maxWidth
        val turn = pageTurn(upright, smallestWidthDp, activity?.isInMultiWindowMode == true, side)
        val density = LocalDensity.current
        val direction = LocalLayoutDirection.current
        val safe = WindowInsets.safeDrawing
        val (left, top, right, bottom) =
            turn.margins(
                safe.getLeft(density, direction),
                safe.getTop(density),
                safe.getRight(density, direction),
                safe.getBottom(density),
            )
        val margins = WindowInsets(left, top, right, bottom).asPaddingValues()

        Box(Modifier.fillMaxSize().turned(turn)) {
            // The printer frame is landscape: crop it to a page of that shape instead of letterboxing, but
            // show all of it on an upright one. Pinch-zoom / pan work as in the inline preview.
            CameraStage(
                vm = vm,
                modifier = Modifier.fillMaxSize(),
                contentScale = if (upright && turn == PageTurn.None) ContentScale.Fit else ContentScale.Crop,
            )
            FilledIconButton(
                onClick = onClose,
                colors =
                    IconButtonDefaults.filledIconButtonColors(
                        containerColor = MaterialTheme.colorScheme.surface.copy(alpha = 0.85f),
                    ),
                modifier =
                    Modifier
                        .align(Alignment.TopEnd)
                        .padding(margins)
                        .padding(12.dp),
            ) {
                Icon(Icons.Filled.Close, stringResource(R.string.close_camera))
            }
            // Shutter on the camera-side edge, where the thumb rests in landscape.
            CameraShutter(
                vm = vm,
                modifier =
                    Modifier
                        .align(Alignment.BottomStart)
                        .padding(margins)
                        .padding(start = 20.dp, bottom = 12.dp),
                diameter = 48.dp,
            )
        }
    }
}
