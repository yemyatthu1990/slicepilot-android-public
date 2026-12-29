package world.yemyat.slicepilot.ui

import android.os.Build
import android.view.WindowManager
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.rememberSplineBasedDecay
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.itemsIndexed
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.PagerState
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.BrokenImage
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.GridView
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.unit.toSize
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.ui.theme.BrandCyan
import world.yemyat.slicepilot.ui.theme.Radius

/** Photos to look at full screen: on the one at [page], or as a page of them all. */
internal data class PhotoGalleryRequest(
    val photos: List<String>,
    val page: Int,
    val overview: Boolean = false,
)

/** The copy to load for a photo drawn [edge] px long: a quarter of enlargement doesn't show. */
internal fun photoSizeFor(edge: Float): Int = intArrayOf(PHOTO_PAGE, PHOTO_WIDE).firstOrNull { edge <= it * 1.25f } ?: PHOTO_DETAIL

/**
 * A model's photos on its own page: one large, a strip of the others below. A tap opens it full
 * screen, the counter opens the overview of all.
 */
@Composable
internal fun PhotoCarousel(
    photos: List<String>,
    state: PagerState,
    modifier: Modifier,
    onOpen: (page: Int, overview: Boolean) -> Unit,
) {
    val scope = rememberCoroutineScope()
    val strip = rememberLazyListState()
    LaunchedEffect(state.currentPage) {
        val shown = strip.layoutInfo
        val tile = shown.visibleItemsInfo.firstOrNull { it.index == state.currentPage }
        if (tile == null || tile.offset < 0 || tile.offset + tile.size > shown.viewportEndOffset) {
            strip.animateScrollToItem((state.currentPage - 1).coerceAtLeast(0))
        }
    }
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Box(modifier.clip(RoundedCornerShape(Radius.md))) {
            HorizontalPager(state = state, modifier = Modifier.fillMaxSize()) { page ->
                val label = stringResource(R.string.br_photo_of, page + 1, photos.size)
                RemoteImage(
                    photos[page],
                    Modifier
                        .fillMaxSize()
                        .clickable { onOpen(page, false) }
                        .semantics { contentDescription = label },
                    maxDimPx = PHOTO_PAGE,
                )
            }
            if (photos.size > 1) {
                val press = remember { MutableInteractionSource() }
                Box(
                    Modifier
                        .align(Alignment.BottomEnd)
                        .clickable(press, indication = null) { onOpen(state.currentPage, true) }
                        .padding(8.dp),
                ) {
                    Row(
                        Modifier
                            .clip(CircleShape)
                            .background(Color.Black.copy(alpha = 0.6f))
                            .indication(press, ripple(color = Color.White))
                            .padding(horizontal = 12.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Icon(
                            Icons.Filled.GridView,
                            contentDescription = stringResource(R.string.all_photos),
                            tint = Color.White,
                            modifier = Modifier.size(16.dp),
                        )
                        Text(
                            "${state.currentPage + 1}/${photos.size}",
                            color = Color.White,
                            fontSize = 13.sp,
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                }
            }
        }
        if (photos.size > 1) {
            LazyRow(
                state = strip,
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                itemsIndexed(photos) { index, photo ->
                    PhotoTile(
                        photo,
                        stringResource(R.string.br_photo_of, index + 1, photos.size),
                        current = index == state.currentPage,
                        modifier = Modifier.size(90.dp),
                        corner = 12.dp,
                    ) { scope.launch { state.animateScrollToPage(index) } }
                }
            }
        }
    }
}

/** One of several photos, square, ringed if it is the [current] one. */
@Composable
private fun PhotoTile(
    photo: String,
    label: String,
    current: Boolean,
    modifier: Modifier,
    corner: Dp,
    background: Color = MaterialTheme.colorScheme.surfaceVariant,
    onClick: () -> Unit,
) {
    val shape = RoundedCornerShape(corner)
    RemoteImage(
        photo,
        modifier
            .clip(shape)
            .then(if (current) Modifier.border(2.dp, BrandCyan, shape) else Modifier)
            .clickable(onClick = onClick)
            .semantics {
                contentDescription = label
                selected = current
            },
        maxDimPx = PHOTO_TILE,
        background = background,
    )
}

/**
 * Photos over the whole screen, on black: one at a time to page through and zoom into, or all of them
 * as tiles. Back goes from a photo to the tiles it was picked from, and from anywhere else to the page
 * underneath. [onPage] is told which photo is being looked at.
 */
@Composable
internal fun PhotoGallery(
    request: PhotoGalleryRequest,
    onPage: suspend (Int) -> Unit,
    onClose: () -> Unit,
) {
    val photos = request.photos
    val pager = rememberPagerState(request.page.coerceIn(photos.indices)) { photos.size }
    val grid = rememberLazyGridState()
    var overview by remember { mutableStateOf(request.overview) }
    var viewing by remember { mutableStateOf(!request.overview) }
    // Where a photo grows out of and shrinks back to: its tile.
    var tile by remember { mutableStateOf(TransformOrigin.Center) }
    var screen by remember { mutableStateOf(IntSize.Zero) }

    fun findTile(page: Int) {
        val item = grid.layoutInfo.visibleItemsInfo.firstOrNull { it.index == page }
        tile =
            if (item == null) {
                TransformOrigin.Center
            } else {
                // The grid ends where the screen does, below the bar and between the edges of a cutout.
                val left = (screen.width - grid.layoutInfo.viewportSize.width) / 2f
                val top = (screen.height - grid.layoutInfo.viewportSize.height).toFloat()
                TransformOrigin(
                    (left + item.offset.x + item.size.width / 2f) / screen.width,
                    (top + item.offset.y + item.size.height / 2f) / screen.height,
                )
            }
    }

    fun back() {
        if (viewing && overview) {
            findTile(pager.currentPage)
            viewing = false
        } else {
            onClose()
        }
    }

    LaunchedEffect(pager.settledPage) { onPage(pager.settledPage) }
    Dialog(
        onDismissRequest = ::back,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        BlackWindow()
        Box(Modifier.fillMaxSize().onSizeChanged { screen = it }) {
            if (overview) {
                PhotoOverview(
                    photos = photos,
                    current = pager.currentPage,
                    state = grid,
                    onPick = { page ->
                        // Not scrollToPage: it waits for the pager to be on screen, which it isn't yet.
                        pager.requestScrollToPage(page)
                        findTile(page)
                        viewing = true
                    },
                    onClose = onClose,
                    // Behind a photo, the tiles are not there for a screen reader.
                    modifier = if (viewing) Modifier.clearAndSetSemantics { } else Modifier,
                )
            }
            AnimatedVisibility(
                visible = viewing,
                enter = fadeIn(tween(160)) + scaleIn(tween(220), initialScale = 0.3f, transformOrigin = tile),
                exit = fadeOut(tween(200)) + scaleOut(tween(220), targetScale = 0.3f, transformOrigin = tile),
            ) {
                PhotoPager(
                    photos = photos,
                    pager = pager,
                    viewing = viewing,
                    fromOverview = overview,
                    onOverview = {
                        tile = TransformOrigin.Center
                        overview = true
                        viewing = false
                    },
                    onBack = ::back,
                )
            }
        }
    }
}

/** Edge to edge, around a camera cutout too, with the clock and battery in white in the light theme. */
@Composable
private fun BlackWindow() {
    val view = LocalView.current
    DisposableEffect(view) {
        val window = (view.parent as? DialogWindowProvider)?.window ?: return@DisposableEffect onDispose { }
        window.setDimAmount(0f)
        window.attributes =
            window.attributes.apply {
                layoutInDisplayCutoutMode =
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                    } else {
                        WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                    }
            }
        WindowCompat.getInsetsController(window, view).apply {
            isAppearanceLightStatusBars = false
            isAppearanceLightNavigationBars = false
        }
        onDispose { }
    }
}

/** The bar over the photo and over the tiles: out on the left, where you are, and all photos. */
@Composable
private fun PhotoBar(
    title: String,
    back: Boolean,
    onBack: () -> Unit,
    onOverview: (() -> Unit)?,
    modifier: Modifier = Modifier,
) {
    Row(
        modifier
            .fillMaxWidth()
            .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal))
            .padding(4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton(onClick = onBack) {
            Icon(
                if (back) Icons.AutoMirrored.Filled.ArrowBack else Icons.Filled.Close,
                stringResource(if (back) R.string.back else R.string.close),
                tint = Color.White,
            )
        }
        Text(
            title,
            modifier = Modifier.weight(1f),
            textAlign = TextAlign.Center,
            color = Color.White,
            fontSize = 16.sp,
            fontWeight = FontWeight.SemiBold,
        )
        if (onOverview != null) {
            IconButton(onClick = onOverview) {
                Icon(Icons.Filled.GridView, stringResource(R.string.all_photos), tint = Color.White)
            }
        } else {
            Spacer(Modifier.size(48.dp))
        }
    }
}

@Composable
private fun PhotoOverview(
    photos: List<String>,
    current: Int,
    state: LazyGridState,
    onPick: (Int) -> Unit,
    onClose: () -> Unit,
    modifier: Modifier,
) {
    BoxWithConstraints(modifier.fillMaxSize().background(Color.Black)) {
        val columns = photoGridColumnsFor(maxWidth) + 1
        // The photo that was being looked at, half way down the screen.
        val above = with(LocalDensity.current) { ((maxHeight - maxWidth / columns) / 2).roundToPx() }
        LaunchedEffect(current, columns) {
            if (state.layoutInfo.visibleItemsInfo.none { it.index == current }) state.scrollToItem(current, -above)
        }
        Column {
            PhotoBar(stringResource(R.string.all_photos), back = false, onBack = onClose, onOverview = null)
            LazyVerticalGrid(
                columns = GridCells.Fixed(columns),
                state = state,
                modifier =
                    Modifier
                        .weight(1f)
                        .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
                contentPadding =
                    PaddingValues(
                        start = 4.dp,
                        end = 4.dp,
                        top = 4.dp,
                        bottom = 4.dp + WindowInsets.safeDrawing.asPaddingValues().calculateBottomPadding(),
                    ),
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                itemsIndexed(photos) { index, photo ->
                    PhotoTile(
                        photo,
                        stringResource(R.string.br_photo_of, index + 1, photos.size),
                        current = index == current,
                        modifier = Modifier.aspectRatio(1f),
                        corner = 6.dp,
                        background = Color.White.copy(alpha = 0.08f),
                    ) { onPick(index) }
                }
            }
        }
    }
}

/** One photo at a time. A tap clears the bar away; pulling the photo down leaves it. */
@Composable
private fun PhotoPager(
    photos: List<String>,
    pager: PagerState,
    viewing: Boolean,
    fromOverview: Boolean,
    onOverview: () -> Unit,
    onBack: () -> Unit,
) {
    var bar by remember { mutableStateOf(true) }
    var pulled by remember { mutableFloatStateOf(0f) }
    val inPlace by remember { derivedStateOf { pulled == 0f } }
    val scope = rememberCoroutineScope()
    val enough = with(LocalDensity.current) { 120.dp.toPx() }
    val flick = with(LocalDensity.current) { 900.dp.toPx() }
    // Picked again while it was still shrinking back into its tile.
    LaunchedEffect(viewing) { if (viewing) pulled = 0f }
    Box(
        Modifier
            .fillMaxSize()
            .drawBehind { drawRect(Color.Black, alpha = 1f - (pulled / size.height * 1.6f).coerceIn(0f, 0.8f)) },
    ) {
        HorizontalPager(
            state = pager,
            modifier = Modifier.fillMaxSize(),
            pageSpacing = 16.dp,
            // The neighbours are fetched while this one is being looked at.
            beyondViewportPageCount = 1,
        ) { page ->
            PhotoPage(
                photo = photos[page],
                label = stringResource(R.string.br_photo_of, page + 1, photos.size),
                current = page == pager.settledPage,
                pulled = { pulled },
                onPull = { pulled = (pulled + it).coerceAtLeast(0f) },
                onLetGo = { speed ->
                    if (pulled > enough || (pulled > 0f && speed > flick)) {
                        onBack()
                    } else {
                        scope.launch { animate(pulled, 0f, animationSpec = tween(180)) { value, _ -> pulled = value } }
                    }
                },
                onTap = { bar = !bar },
            )
        }
        AnimatedVisibility(visible = bar && inPlace, enter = fadeIn(), exit = fadeOut()) {
            PhotoBar(
                if (photos.size > 1) "${pager.currentPage + 1} / ${photos.size}" else "",
                back = fromOverview,
                onBack = onBack,
                onOverview = onOverview.takeIf { photos.size > 1 },
                // Dark enough for white signs on a white photo, and on below them so that it ends softly.
                modifier =
                    Modifier
                        .background(
                            Brush.verticalGradient(
                                0f to Color.Black.copy(alpha = 0.65f),
                                0.7f to Color.Black.copy(alpha = 0.5f),
                                1f to Color.Transparent,
                            ),
                        ).padding(bottom = 24.dp),
            )
        }
    }
}

/**
 * One photo, all of it, to pinch or double tap into. It shows the copy that is already here at once,
 * then the one for this screen, and once it is drawn bigger than that, the sharpest there is.
 */
@Composable
private fun PhotoPage(
    photo: String,
    label: String,
    current: Boolean,
    pulled: () -> Float,
    onPull: (Float) -> Unit,
    onLetGo: (speed: Float) -> Unit,
    onTap: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val decay = rememberSplineBasedDecay<Offset>()
    val zoom = remember(photo) { PhotoZoom() }
    var screen by remember { mutableStateOf(Size.Zero) }
    var shown by remember(photo) { mutableStateOf(ImageEngine.peekAny(photo)) }
    // The copy for this screen didn't come. A smaller one may show all the same.
    var failed by remember(photo) { mutableStateOf(false) }
    var attempt by remember(photo) { mutableIntStateOf(0) }
    val tap by rememberUpdatedState(onTap)

    fun show(copy: ImageBitmap) {
        if (copy.width > (shown?.width ?: 0)) shown = copy
    }

    LaunchedEffect(photo, attempt) {
        failed = false
        if (shown == null) ImageEngine.loadSmaller(context, photo)?.let(::show)
        val arrived = ImageEngine.load(context, photo, PHOTO_PAGE)
        arrived?.let(::show)
        failed = arrived == null
    }
    val wanted by remember(zoom) { derivedStateOf { photoSizeFor(zoom.drawnEdge) } }
    var sharpest by remember(photo) { mutableIntStateOf(PHOTO_PAGE) }
    if (current && wanted > sharpest) {
        LaunchedEffect(photo, wanted) {
            // Not for every size a pinch passes through.
            delay(150)
            ImageEngine.load(context, photo, wanted)?.let {
                show(it)
                sharpest = wanted
            }
        }
    }
    // Both read here and not in the SideEffect, which by itself isn't run again when they change.
    val copy = shown
    val box = screen
    if (copy != null) SideEffect { zoom.fit(Size(copy.width.toFloat(), copy.height.toFloat()), box) }
    val zoomed by remember(zoom) { derivedStateOf { zoom.zoomed } }
    LaunchedEffect(current) {
        if (!current) {
            zoom.reset()
            // The sharpest copy can take 38 MB, too much to hold for a photo that isn't looked at.
            if (sharpest > PHOTO_PAGE) {
                ImageEngine.load(context, photo, PHOTO_PAGE)?.let {
                    shown = it
                    sharpest = PHOTO_PAGE
                }
            }
        } else if (failed) {
            // Fetched ahead at a moment without a network.
            attempt++
        }
    }

    Box(
        Modifier
            .fillMaxSize()
            .clipToBounds()
            .onSizeChanged { screen = it.toSize() }
            .semantics { contentDescription = label }
            // From the outside in: the innermost sees a touch first and keeps it if it is for the photo.
            .draggable(
                rememberDraggableState(onPull),
                Orientation.Vertical,
                enabled = !zoomed,
                onDragStopped = { onLetGo(it) },
            ).pointerInput(zoom) { detectTapGestures(onDoubleTap = { zoom.toggle(scope, it) }) { tap() } }
            .pointerInput(zoom) { zoomAndPan(zoom, scope, decay) },
        contentAlignment = Alignment.Center,
    ) {
        if (copy != null) {
            Image(
                bitmap = copy,
                contentDescription = null,
                contentScale = ContentScale.Fit,
                modifier =
                    Modifier.fillMaxSize().graphicsLayer {
                        val down = pulled()
                        scaleX = zoom.scale * (1f - 0.3f * (down / this.size.height).coerceIn(0f, 1f))
                        scaleY = scaleX
                        translationX = zoom.offset.x
                        translationY = zoom.offset.y + down
                    },
            )
        } else if (failed) {
            Column(
                modifier = Modifier.graphicsLayer { translationY = pulled() },
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Icon(Icons.Filled.BrokenImage, null, Modifier.size(40.dp), tint = Color.White.copy(alpha = 0.6f))
                TextButton(onClick = { attempt++ }) { Text(stringResource(R.string.try_again), color = Color.White) }
            }
        } else {
            CircularProgressIndicator(color = Color.White, strokeWidth = 2.dp, modifier = Modifier.size(32.dp))
        }
    }
}
