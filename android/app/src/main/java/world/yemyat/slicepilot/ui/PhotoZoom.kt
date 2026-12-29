package world.yemyat.slicepilot.ui

import androidx.compose.animation.core.AnimationState
import androidx.compose.animation.core.DecayAnimationSpec
import androidx.compose.animation.core.VectorConverter
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.animateDecay
import androidx.compose.animation.core.tween
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.geometry.center
import androidx.compose.ui.geometry.isSpecified
import androidx.compose.ui.geometry.lerp
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.input.pointer.util.addPointerInputChange
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlin.math.abs

/** How much bigger than fitting the screen a photo can be made. */
private const val MAX_ZOOM = 5f

/**
 * How a full-screen photo is zoomed and moved. At [scale] 1 all of it shows; [offset] is how far its
 * middle is from the screen's, in px, and never lets go of the screen's edges.
 */
@Stable
internal class PhotoZoom {
    var scale by mutableFloatStateOf(1f)
        private set
    var offset by mutableStateOf(Offset.Zero)
        private set

    /** The screen, and the photo as it fits in it. */
    private var box by mutableStateOf(Size.Zero)
    private var fitted by mutableStateOf(Size.Zero)
    private var motion: Job? = null

    val zoomed: Boolean get() = scale > 1.01f

    /** The photo's longest edge as it is drawn now, in px. */
    val drawnEdge: Float get() = fitted.maxDimension * scale

    /** Called with every layout: the screen turns, and a sharper copy can be a pixel off in shape. */
    fun fit(
        photo: Size,
        screen: Size,
    ) {
        if (photo.minDimension <= 0f || screen.minDimension <= 0f) return
        val ratio = minOf(screen.width / photo.width, screen.height / photo.height)
        box = screen
        fitted = photo * ratio
        offset = bounded(offset, scale)
    }

    /** How far the photo can be moved either way at [scale] before its edge would come in. */
    private fun room(scale: Float) =
        Offset(
            ((fitted.width * scale - box.width) / 2f).coerceAtLeast(0f),
            ((fitted.height * scale - box.height) / 2f).coerceAtLeast(0f),
        )

    private fun bounded(
        offset: Offset,
        scale: Float,
    ): Offset {
        val room = room(scale)
        return Offset(offset.x.coerceIn(-room.x, room.x), offset.y.coerceIn(-room.y, room.y))
    }

    /** Zooms by [by] around [focus], a point on the screen that keeps its place, and moves by [pan]. */
    fun transform(
        by: Float,
        pan: Offset,
        focus: Offset,
    ) {
        if (fitted == Size.Zero || !focus.isSpecified) return
        val next = (scale * by).coerceIn(1f, MAX_ZOOM)
        offset = bounded(around(focus, next) + pan, next)
        scale = next
    }

    private fun around(
        focus: Offset,
        next: Float,
    ): Offset = (focus - box.center).let { it - (it - offset) * (next / scale) }

    /** Whether a one-finger drag of [by] moves the photo: zoomed in, with more of it to show that way. */
    fun takes(by: Offset): Boolean {
        if (!zoomed) return false
        if (abs(by.y) > abs(by.x)) return true
        val room = room(scale).x
        return if (by.x > 0) offset.x < room - 1f else offset.x > 1f - room
    }

    fun reset() {
        stop()
        scale = 1f
        offset = Offset.Zero
    }

    /** A new touch holds the photo where it is. */
    fun stop() {
        motion?.cancel()
    }

    private fun CoroutineScope.move(block: suspend () -> Unit) {
        stop()
        motion = launch { block() }
    }

    /** Double tap: in on that spot, far enough to fill the screen where that is not too much; or back out. */
    fun toggle(
        scope: CoroutineScope,
        at: Offset,
    ) {
        if (fitted == Size.Zero) return
        val fill = maxOf(box.width / fitted.width, box.height / fitted.height)
        scope.move { zoomTo(if (zoomed) 1f else fill.coerceIn(2f, 3f), at) }
    }

    /** After the last finger: glide on, or back to fitting the screen if it nearly did. */
    fun release(
        scope: CoroutineScope,
        velocity: Offset,
        decay: DecayAnimationSpec<Offset>,
    ) {
        scope.move {
            if (scale < 1.1f) {
                zoomTo(1f, box.center)
            } else {
                AnimationState(Offset.VectorConverter, offset, velocity).animateDecay(decay) {
                    offset = bounded(value, scale)
                    if (offset.x != value.x && offset.y != value.y) cancelAnimation()
                }
            }
        }
    }

    private suspend fun zoomTo(
        target: Float,
        focus: Offset,
    ) {
        val fromScale = scale
        val fromOffset = offset
        val toOffset = bounded(around(focus, target), target)
        animate(0f, 1f, animationSpec = tween(220)) { part, _ ->
            scale = fromScale + (target - fromScale) * part
            offset = lerp(fromOffset, toOffset, part)
        }
    }
}

/**
 * Two fingers always zoom and move the photo. One finger only moves it while there is more of it to
 * show that way; every other drag is left to the pager and to pulling the photo down to close it.
 */
internal suspend fun PointerInputScope.zoomAndPan(
    zoom: PhotoZoom,
    scope: CoroutineScope,
    decay: DecayAnimationSpec<Offset>,
) = awaitEachGesture {
    awaitFirstDown(requireUnconsumed = false)
    zoom.stop()
    val speed = VelocityTracker()
    var travelled = Offset.Zero
    // Whose drag it is; null until the finger has moved far enough to tell.
    var ours: Boolean? = null
    do {
        val event = awaitPointerEvent()
        val fingers = event.changes.filter { it.pressed }
        val pan = event.calculatePan()
        if (fingers.size > 1) {
            ours = true
            speed.resetTracking()
        } else if (ours == null) {
            travelled += pan
            if (travelled.getDistance() > viewConfiguration.touchSlop) ours = zoom.takes(travelled)
        }
        if (ours == true) {
            zoom.transform(event.calculateZoom(), pan, event.calculateCentroid(useCurrent = false))
            event.changes.forEach { if (it.positionChanged()) it.consume() }
            fingers.singleOrNull()?.let(speed::addPointerInputChange)
        }
    } while (fingers.isNotEmpty())
    if (ours == true) {
        val velocity = speed.calculateVelocity()
        zoom.release(scope, Offset(velocity.x, velocity.y), decay)
    }
}
