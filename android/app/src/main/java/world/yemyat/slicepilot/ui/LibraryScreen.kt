package world.yemyat.slicepilot.ui

import android.graphics.BitmapFactory
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items as gridItems
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Bookmark
import androidx.compose.material.icons.filled.CollectionsBookmark
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.FolderOpen
import androidx.compose.material.icons.filled.PhotoCamera
import androidx.compose.material.icons.filled.PhotoLibrary
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Print
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.VideoLibrary
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import world.yemyat.slicepilot.repo.FavoriteModel
import world.yemyat.slicepilot.repo.FavoritesStore
import world.yemyat.slicepilot.repo.GcodeHistoryEntry
import world.yemyat.slicepilot.repo.GcodeHistoryStore
import world.yemyat.slicepilot.repo.ModelBrowser
import world.yemyat.slicepilot.repo.ModelListing
import world.yemyat.slicepilot.repo.ModelSource
import world.yemyat.slicepilot.repo.SavedSourceState
import world.yemyat.slicepilot.ui.components.WavyDots
import world.yemyat.slicepilot.ui.theme.BrandButton
import world.yemyat.slicepilot.ui.theme.BrandCard
import world.yemyat.slicepilot.ui.theme.BrandIconButton
import world.yemyat.slicepilot.ui.theme.ButtonRole
import world.yemyat.slicepilot.ui.theme.ButtonSize
import world.yemyat.slicepilot.ui.theme.LanternGold
import world.yemyat.slicepilot.ui.theme.Radius
import world.yemyat.slicepilot.ui.theme.SegmentedControl
import world.yemyat.slicepilot.ui.theme.Space
import java.io.File
import java.util.Date
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.res.stringResource
import world.yemyat.slicepilot.R

/**
 * The Files tab: everything the app keeps on this device, in three shelves —
 * the models you saved, the g-code you sliced, and the pictures the printer's camera took.
 *
 * The shelves are a segmented control rather than chips because the tab has nothing else
 * to navigate. Each segment carries its own count, so the tab says what is inside —
 * before and after — without a second heading repeating it per shelf.
 *
 * G-code gets its own shelf because it is a different thing to keep: the slice is what a
 * print is sent from, and until now the app remembered exactly one of them.
 */
@Composable
fun LibraryScreen(
    vm: AppViewModel,
    favorites: FavoritesStore,
    browser: ModelBrowser,
    onFindModels: () -> Unit,
) {
    val tab by vm.libraryTab.collectAsStateWithLifecycle()
    val entries by favorites.entries.collectAsStateWithLifecycle()
    val gcodes by vm.gcodeHistory.entries.collectAsStateWithLifecycle()
    val photos by vm.photos.collectAsStateWithLifecycle()
    val savedTimelapses by vm.savedTimelapses.collectAsStateWithLifecycle()
    val timelapseCapabilities by vm.timelapseCapabilities.collectAsStateWithLifecycle()
    val browse by browser.state.collectAsStateWithLifecycle()
    val bambuCloudLoggedIn by vm.bambuCloudLoggedIn.collectAsStateWithLifecycle()
    val printers by vm.printers.collectAsStateWithLifecycle()
    val cloudMessage by vm.cloudMessage.collectAsStateWithLifecycle()
    var timelapsesSheetOpen by remember { mutableStateOf(false) }

    val signedInSources =
        remember(
            browse.bambuSignedIn,
            bambuCloudLoggedIn,
            browse.printablesSignedIn,
            browse.cultsSignedIn,
            printers,
            cloudMessage,
        ) {
            buildList {
                if ((browse.bambuSignedIn || bambuCloudLoggedIn) && browser.bambuToken.isNotBlank()) {
                    add(ModelSource.MAKERWORLD)
                }
                if (browse.printablesSignedIn) add(ModelSource.PRINTABLES)
                if (browser.hasNexprintSession) add(ModelSource.NEXPRINT)
                if (browse.cultsSignedIn) add(ModelSource.CULTS3D)
            }
        }

    LaunchedEffect(tab, signedInSources) {
        if (tab == LibraryTab.MODELS) {
            browser.loadSavedModels(signedInSources)
        }
    }

    val remoteCount =
        remember(signedInSources, browse.savedModels) {
            signedInSources.sumOf { src -> browse.savedModels[src]?.models?.size ?: 0 }
        }

    BoxWithConstraints(
        modifier = Modifier.fillMaxSize(),
        contentAlignment = Alignment.TopCenter,
    ) {
        val spec = feedLayoutSpecFor(maxWidth)
        val listColumns = libraryListColumnsFor(maxWidth)
        val isCompact = spec.widthClass == WindowWidthClass.Compact
        val isExpanded = spec.widthClass == WindowWidthClass.Expanded
        val shelfCounts =
            mapOf(
                LibraryTab.MODELS to (entries.size + remoteCount),
                LibraryTab.GCODE to gcodes.size,
                LibraryTab.PHOTOS to (photos.size + savedTimelapses.size),
            )

        Column(
            modifier =
                Modifier
                    .fillMaxSize()
                    .widthIn(max = spec.maxContentWidth)
                    .statusBarsPadding()
                    .let { if (spec.useNavigationRail) it.navigationBarsPadding() else it }
                    .padding(horizontal = spec.horizontalPadding),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Spacer(Modifier.height(if (isCompact) 6.dp else 14.dp))
            if (isExpanded) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(24.dp),
                ) {
                    Text(
                        stringResource(R.string.files),
                        fontSize = 26.sp,
                        fontWeight = FontWeight.Bold,
                        color = MaterialTheme.colorScheme.onBackground,
                    )
                    Spacer(Modifier.weight(1f))
                    Box(Modifier.width(440.dp)) {
                        SegmentedShelf(
                            selected = tab,
                            onSelect = { vm.selectLibraryTab(it) },
                            counts = shelfCounts,
                        )
                    }
                }
            } else {
                Text(
                    stringResource(R.string.files),
                    fontSize = 26.sp,
                    fontWeight = FontWeight.Bold,
                    color = MaterialTheme.colorScheme.onBackground,
                )
                Box(Modifier.fillMaxWidth().widthIn(max = 520.dp)) {
                    SegmentedShelf(
                        selected = tab,
                        onSelect = { vm.selectLibraryTab(it) },
                        counts = shelfCounts,
                    )
                }
            }

            when (tab) {
                LibraryTab.MODELS -> {
                    SavedModels(
                        vm = vm,
                        favorites = favorites,
                        entries = entries,
                        signedInSources = signedInSources,
                        savedBySource = browse.savedModels,
                        onOpenRemote = { browser.openDetail(it) },
                        onRefreshSource = { browser.refreshSavedSource(it) },
                        onCultsCheck = { browser.cultsCheckForSaved() },
                        columns = listColumns,
                        compact = isCompact,
                        onFindModels = onFindModels,
                    )
                }

                LibraryTab.GCODE -> {
                    SlicedGcode(
                        vm = vm,
                        columns = listColumns,
                        compact = isCompact,
                        onFindModels = onFindModels,
                    )
                }

                LibraryTab.PHOTOS -> {
                    CameraPhotos(
                        vm = vm,
                        savedTimelapses = savedTimelapses,
                        canBrowsePrinterTimelapses = timelapseCapabilities.canList,
                        onBrowsePrinterTimelapses = { timelapsesSheetOpen = true },
                        compact = isCompact,
                    )
                }
            }
        }
    }

    if (timelapsesSheetOpen) {
        TimelapseVideosSheet(
            vm = vm,
            onDismiss = {
                timelapsesSheetOpen = false
                vm.refreshSavedTimelapses()
            },
        )
    }
}

/**
 * Models | G-code | Photos as one control. Each half carries its own count, so the tab says
 * what is inside without opening either shelf.
 */
@Composable
private fun SegmentedShelf(
    selected: LibraryTab,
    onSelect: (LibraryTab) -> Unit,
    counts: Map<LibraryTab, Int>,
) {
    val shelves = LibraryTab.values().toList()
    SegmentedControl(
        options =
            shelves.map {
                val label =
                    when (it) {
                        LibraryTab.MODELS -> stringResource(R.string.br_shelf_models)
                        LibraryTab.GCODE -> stringResource(R.string.br_shelf_gcode)
                        LibraryTab.PHOTOS -> stringResource(R.string.br_shelf_media)
                    }
                "$label · ${counts[it] ?: 0}"
            },
        selectedIndex = shelves.indexOf(selected),
        onSelect = { onSelect(shelves[it]) },
    )
}

/**
 * The "Models" shelf: locally kept models plus remote saved / shortlisted / favorited models
 * from any model site the user is signed into (MakerWorld, Printables, Nexprint, Cults3D).
 */
@Composable
private fun SavedModels(
    vm: AppViewModel,
    favorites: FavoritesStore,
    entries: List<FavoriteModel>,
    signedInSources: List<ModelSource>,
    savedBySource: Map<ModelSource, SavedSourceState>,
    onOpenRemote: (ModelListing) -> Unit,
    onRefreshSource: (ModelSource) -> Unit,
    onCultsCheck: () -> Unit,
    columns: Int = 1,
    compact: Boolean = true,
    onFindModels: () -> Unit,
) {
    var confirmRemove by remember { mutableStateOf<FavoriteModel?>(null) }
    var selectedFilter by rememberSaveable { mutableStateOf("all") }

    // If the user signs out of the currently selected site, return to "All".
    LaunchedEffect(signedInSources) {
        if (selectedFilter != "all" && selectedFilter != "device" && signedInSources.none { it.id == selectedFilter }) {
            selectedFilter = "all"
        }
    }

    val localKeys =
        remember(entries) {
            entries.mapNotNull { e -> e.listingId.takeIf { it.isNotBlank() }?.let { "${e.source}|$it" } }.toSet()
        }

    val removing = confirmRemove
    if (removing != null) {
        AlertDialog(
            onDismissRequest = { confirmRemove = null },
            title = { Text(stringResource(R.string.remove_from_my_models)) },
            text = { Text(stringResource(R.string.ui_photo_delete_app, removing.name)) },
            confirmButton = {
                TextButton(onClick = {
                    confirmRemove = null
                    favorites.remove(removing.id)
                }) { Text(stringResource(R.string.remove)) }
            },
            dismissButton = {
                TextButton(onClick = { confirmRemove = null }) { Text(stringResource(R.string.keep)) }
            },
        )
    }

    // No signed-in sites: keep the classic on-device shelf untouched with zero extra chrome.
    if (signedInSources.isEmpty()) {
        OnDeviceModelsList(
            entries = entries,
            columns = columns,
            compact = compact,
            onOpen = { vm.requestLoadModel(it.path) },
            onRemove = { confirmRemove = it },
            onFindModels = onFindModels,
        )
        return
    }

    Column(
        modifier = Modifier.fillMaxSize(),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        // Filter chips: All | On device | MakerWorld | Printables | Nexprint | Cults3D (signed-in only)
        Row(
            modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            FilterChip(
                selected = selectedFilter == "all",
                onClick = { selectedFilter = "all" },
                label = { Text(stringResource(R.string.all)) },
            )
            FilterChip(
                selected = selectedFilter == "device",
                onClick = { selectedFilter = if (selectedFilter == "device") "all" else "device" },
                label = {
                    val base = stringResource(R.string.br_on_device)
                    Text(if (entries.isNotEmpty()) "$base · ${entries.size}" else base)
                },
            )
            signedInSources.forEach { src ->
                val st = savedBySource[src]
                val count = st?.models?.size ?: 0
                FilterChip(
                    selected = selectedFilter == src.id,
                    onClick = { selectedFilter = if (selectedFilter == src.id) "all" else src.id },
                    label = { Text(if (count > 0) "${src.label} · $count" else src.label) },
                )
            }
        }

        val showDevice = selectedFilter == "all" || selectedFilter == "device"
        val visibleSources =
            when (selectedFilter) {
                "all" -> signedInSources
                "device" -> emptyList()
                else -> signedInSources.filter { it.id == selectedFilter }
            }

        if (selectedFilter == "device") {
            OnDeviceModelsList(
                entries = entries,
                columns = columns,
                compact = compact,
                onOpen = { vm.requestLoadModel(it.path) },
                onRemove = { confirmRemove = it },
                onFindModels = onFindModels,
            )
            return@Column
        }

        val anyRemoteBusyOrPopulated =
            visibleSources.any { src ->
                val st = savedBySource[src]
                st == null || st.loading || st.models.isNotEmpty() || st.error != null || st.needsCheck
            }
        if (selectedFilter == "all" && entries.isEmpty() && !anyRemoteBusyOrPopulated) {
            EmptyShelf(
                icon = Icons.Filled.CollectionsBookmark,
                title = stringResource(R.string.nothing_kept_yet),
                body = stringResource(R.string.br_star_to_save),
                action = stringResource(R.string.br_find_models) to onFindModels,
                compact = compact,
            )
            return@Column
        }

        if (columns > 1) {
            LazyVerticalGrid(
                columns = GridCells.Fixed(columns),
                horizontalArrangement = Arrangement.spacedBy(14.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
                contentPadding = PaddingValues(bottom = 24.dp),
                modifier = Modifier.fillMaxSize(),
            ) {
                if (showDevice && entries.isNotEmpty()) {
                    item(span = { GridItemSpan(columns) }, key = "hdr_device") {
                        SavedSectionHeader(
                            title = stringResource(R.string.br_on_device),
                            count = entries.size,
                            onRefresh = null,
                        )
                    }
                    gridItems(entries, key = { "dev_${it.id}" }) { entry ->
                        ModelRow(
                            entry = entry,
                            onOpen = { vm.requestLoadModel(entry.path) },
                            onRemove = { confirmRemove = entry },
                        )
                    }
                }
                visibleSources.forEach { src ->
                    val st = savedBySource[src] ?: SavedSourceState(src, loading = true)
                    item(span = { GridItemSpan(columns) }, key = "hdr_${src.id}") {
                        SavedSectionHeader(
                            title = src.label,
                            count = if (st.loaded) st.models.size else null,
                            onRefresh = if (!st.loading) ({ onRefreshSource(src) }) else null,
                        )
                    }
                    if (st.loading && st.models.isEmpty()) {
                        item(span = { GridItemSpan(columns) }, key = "load_${src.id}") {
                            SavedSourceLoadingCard()
                        }
                    } else if (st.needsCheck) {
                        item(span = { GridItemSpan(columns) }, key = "chk_${src.id}") {
                            SavedSourceCheckCard(onCheck = onCultsCheck)
                        }
                    } else if (st.error != null && st.models.isEmpty()) {
                        item(span = { GridItemSpan(columns) }, key = "err_${src.id}") {
                            SavedSourceErrorCard(
                                message = st.error,
                                onRetry = { onRefreshSource(src) },
                            )
                        }
                    } else if (st.models.isEmpty()) {
                        item(span = { GridItemSpan(columns) }, key = "empty_${src.id}") {
                            Text(
                                stringResource(R.string.br_no_saved_on_site, src.label),
                                fontSize = 13.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.padding(vertical = 4.dp),
                            )
                        }
                    } else {
                        gridItems(st.models, key = { "rem_${src.id}_${it.id}" }) { listing ->
                            RemoteModelRow(
                                listing = listing,
                                sourceLabel = src.label,
                                savedLocally = "${listing.source}|${listing.id}" in localKeys,
                                onOpen = { onOpenRemote(listing) },
                            )
                        }
                    }
                }
            }
        } else {
            LazyColumn(
                verticalArrangement = Arrangement.spacedBy(10.dp),
                contentPadding = PaddingValues(bottom = 24.dp),
                modifier = Modifier.fillMaxSize(),
            ) {
                if (showDevice && entries.isNotEmpty()) {
                    item(key = "hdr_device") {
                        SavedSectionHeader(
                            title = stringResource(R.string.br_on_device),
                            count = entries.size,
                            onRefresh = null,
                        )
                    }
                    items(entries, key = { "dev_${it.id}" }) { entry ->
                        ModelRow(
                            entry = entry,
                            onOpen = { vm.requestLoadModel(entry.path) },
                            onRemove = { confirmRemove = entry },
                        )
                    }
                }
                visibleSources.forEach { src ->
                    val st = savedBySource[src] ?: SavedSourceState(src, loading = true)
                    item(key = "hdr_${src.id}") {
                        SavedSectionHeader(
                            title = src.label,
                            count = if (st.loaded) st.models.size else null,
                            onRefresh = if (!st.loading) ({ onRefreshSource(src) }) else null,
                        )
                    }
                    if (st.loading && st.models.isEmpty()) {
                        item(key = "load_${src.id}") {
                            SavedSourceLoadingCard()
                        }
                    } else if (st.needsCheck) {
                        item(key = "chk_${src.id}") {
                            SavedSourceCheckCard(onCheck = onCultsCheck)
                        }
                    } else if (st.error != null && st.models.isEmpty()) {
                        item(key = "err_${src.id}") {
                            SavedSourceErrorCard(
                                message = st.error,
                                onRetry = { onRefreshSource(src) },
                            )
                        }
                    } else if (st.models.isEmpty()) {
                        item(key = "empty_${src.id}") {
                            Text(
                                stringResource(R.string.br_no_saved_on_site, src.label),
                                fontSize = 13.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.padding(vertical = 4.dp),
                            )
                        }
                    } else {
                        items(st.models, key = { "rem_${src.id}_${it.id}" }) { listing ->
                            RemoteModelRow(
                                listing = listing,
                                sourceLabel = src.label,
                                savedLocally = "${listing.source}|${listing.id}" in localKeys,
                                onOpen = { onOpenRemote(listing) },
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun OnDeviceModelsList(
    entries: List<FavoriteModel>,
    columns: Int,
    compact: Boolean,
    onOpen: (FavoriteModel) -> Unit,
    onRemove: (FavoriteModel) -> Unit,
    onFindModels: () -> Unit,
) {
    if (entries.isEmpty()) {
        EmptyShelf(
            icon = Icons.Filled.CollectionsBookmark,
            title = stringResource(R.string.nothing_kept_yet),
            body = stringResource(R.string.br_star_to_save),
            action = stringResource(R.string.br_find_models) to onFindModels,
            compact = compact,
        )
    } else if (columns > 1) {
        LazyVerticalGrid(
            columns = GridCells.Fixed(columns),
            horizontalArrangement = Arrangement.spacedBy(14.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
            contentPadding = PaddingValues(bottom = 24.dp),
            modifier = Modifier.fillMaxSize(),
        ) {
            gridItems(entries, key = { it.id }) { entry ->
                ModelRow(
                    entry = entry,
                    onOpen = { onOpen(entry) },
                    onRemove = { onRemove(entry) },
                )
            }
        }
    } else {
        LazyColumn(
            verticalArrangement = Arrangement.spacedBy(10.dp),
            modifier = Modifier.fillMaxWidth(),
        ) {
            items(entries, key = { it.id }) { entry ->
                ModelRow(
                    entry = entry,
                    onOpen = { onOpen(entry) },
                    onRemove = { onRemove(entry) },
                )
            }
            item { Spacer(Modifier.height(24.dp)) }
        }
    }
}

@Composable
private fun SavedSectionHeader(
    title: String,
    count: Int?,
    onRefresh: (() -> Unit)?,
) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(top = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = if (count != null) "$title · $count" else title,
            fontSize = 14.sp,
            fontWeight = FontWeight.Bold,
            color = MaterialTheme.colorScheme.onBackground,
            modifier = Modifier.weight(1f),
        )
        if (onRefresh != null) {
            IconButton(
                onClick = onRefresh,
                modifier = Modifier.size(32.dp),
            ) {
                Icon(
                    Icons.Filled.Refresh,
                    contentDescription = stringResource(R.string.refresh),
                    modifier = Modifier.size(18.dp),
                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

@Composable
private fun SavedSourceLoadingCard() {
    BrandCard(modifier = Modifier.fillMaxWidth(), contentPadding = Space.md) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(Space.sm),
        ) {
            WavyDots(dotSize = 6.dp, waveHeight = 3.dp)
            Spacer(Modifier.width(4.dp))
            Text(
                stringResource(R.string.br_loading_saved_models),
                fontSize = 13.sp,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

@Composable
private fun SavedSourceCheckCard(onCheck: () -> Unit) {
    BrandCard(modifier = Modifier.fillMaxWidth(), contentPadding = Space.md) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(Space.sm),
        ) {
            Text(
                stringResource(R.string.br_cults_check_hint),
                fontSize = 13.sp,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.weight(1f),
            )
            BrandButton(
                text = stringResource(R.string.ui_continue),
                onClick = onCheck,
                modifier = Modifier.widthIn(min = 110.dp),
                height = ButtonSize.Small,
            )
        }
    }
}

@Composable
private fun SavedSourceErrorCard(
    message: String,
    onRetry: () -> Unit,
) {
    BrandCard(modifier = Modifier.fillMaxWidth(), contentPadding = Space.md) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(Space.sm),
        ) {
            Text(
                message,
                fontSize = 13.sp,
                color = MaterialTheme.colorScheme.error,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            TextButton(onClick = onRetry) {
                Text(stringResource(R.string.br_retry))
            }
        }
    }
}

/** One remote saved / shortlisted / favorited model from a signed-in model site. */
@Composable
private fun RemoteModelRow(
    listing: ModelListing,
    sourceLabel: String,
    savedLocally: Boolean,
    onOpen: () -> Unit,
) {
    val shape = RoundedCornerShape(Radius.md)
    val detailParts =
        buildList {
            add(sourceLabel)
            listing.author?.takeIf { it.isNotBlank() }?.let { add(it) }
            listing.price?.takeIf { it.isNotBlank() }?.let { add(it) }
        }
    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .clip(shape)
                .background(MaterialTheme.colorScheme.surface.copy(alpha = 0.92f))
                .border(BorderStroke(1.dp, LanternGold.copy(alpha = 0.22f)), shape)
                .clickable(onClick = onOpen)
                .padding(12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Box(
            modifier =
                Modifier
                    .size(60.dp)
                    .clip(RoundedCornerShape(Radius.sm))
                    .background(MaterialTheme.colorScheme.surfaceVariant),
            contentAlignment = Alignment.Center,
        ) {
            if (!listing.thumbnailUrl.isNullOrBlank()) {
                RemoteImage(
                    url = listing.thumbnailUrl,
                    modifier = Modifier.fillMaxSize(),
                    contentScale = ContentScale.Crop,
                    maxDimPx = 192,
                )
            } else {
                Icon(
                    Icons.Filled.CollectionsBookmark,
                    contentDescription = null,
                    modifier = Modifier.size(22.dp),
                    tint = MaterialTheme.colorScheme.primary,
                )
            }
            if (savedLocally) {
                Box(
                    modifier =
                        Modifier
                            .align(Alignment.TopEnd)
                            .padding(3.dp)
                            .size(18.dp)
                            .clip(CircleShape)
                            .background(MaterialTheme.colorScheme.surface.copy(alpha = 0.9f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        Icons.Filled.Bookmark,
                        contentDescription = stringResource(R.string.br_on_device),
                        modifier = Modifier.size(12.dp),
                        tint = LanternGold,
                    )
                }
            }
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(
                listing.name,
                fontSize = 15.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                color = MaterialTheme.colorScheme.onSurface,
            )
            Text(
                detailParts.joinToString(" · "),
                fontSize = 11.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Icon(
            Icons.AutoMirrored.Filled.KeyboardArrowRight,
            contentDescription = null,
            modifier = Modifier.size(20.dp),
            tint = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

/** One saved model: thumbnail, name, where it came from, and its size and date. */
@Composable
private fun ModelRow(
    entry: FavoriteModel,
    onOpen: () -> Unit,
    onRemove: () -> Unit,
) {
    val missing = !File(entry.path).exists()
    FileRow(
        title = entry.name,
        detail =
            if (missing) {
                stringResource(R.string.br_file_missing_redownload)
            } else {
                "${entry.source.replaceFirstChar { it.uppercase() }} · " +
                    "${fileSize(entry.sizeBytes)} · ${fileDate(entry.addedAt)}"
            },
        detailColor =
            if (missing) {
                MaterialTheme.colorScheme.error
            } else {
                MaterialTheme.colorScheme.onSurfaceVariant
            },
        enabled = !missing,
        onClick = onOpen,
        onDelete = onRemove,
        leading = { FileTile(entry.thumbPath) },
    )
}

/**
 * The Files tab's row shape: a 60dp tile, a title, one line of detail, and a delete.
 * Every shelf uses it, so a saved model and a g-code read the same way, and the
 * destructive tap always looks destructive.
 */
@Composable
private fun FileRow(
    title: String,
    detail: String,
    onClick: () -> Unit,
    onDelete: () -> Unit,
    onShare: (() -> Unit)? = null,
    detailColor: Color = MaterialTheme.colorScheme.onSurfaceVariant,
    enabled: Boolean = true,
    leading: @Composable () -> Unit,
) {
    val shape = RoundedCornerShape(Radius.md)
    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .clip(shape)
                .background(MaterialTheme.colorScheme.surface.copy(alpha = 0.92f))
                .border(BorderStroke(1.dp, LanternGold.copy(alpha = if (enabled) 0.22f else 0.12f)), shape)
                .clickable(enabled = enabled, onClick = onClick)
                .padding(12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        leading()
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(
                title,
                fontSize = 15.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                color =
                    if (enabled) {
                        MaterialTheme.colorScheme.onSurface
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    },
            )
            Text(
                detail,
                fontSize = 11.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                color = detailColor,
            )
        }
        if (onShare != null) {
            BrandIconButton(
                icon = Icons.Filled.Share,
                contentDescription = stringResource(R.string.share_g_code),
                onClick = onShare,
                size = 42.dp,
                role = ButtonRole.Tonal,
            )
        }
        // Destructive rather than a plain grey circle: the row's own tap opens the
        // file, so the second tap has to say out loud that it deletes.
        BrandIconButton(
            icon = Icons.Filled.Delete,
            contentDescription = stringResource(R.string.delete),
            onClick = onDelete,
            size = 42.dp,
            role = ButtonRole.Destructive,
        )
    }
}

/**
 * The "G-code" shelf: every slice the app finished, newest first. Tapping one reopens its
 * preview, which is also the screen a print starts from — so a job that was sliced but
 * never printed is no longer gone the moment its model is left behind on Home.
 */
@Composable
private fun SlicedGcode(
    vm: AppViewModel,
    columns: Int = 1,
    compact: Boolean = true,
    onFindModels: () -> Unit,
) {
    val history by vm.gcodeHistory.entries.collectAsStateWithLifecycle()
    var confirmDelete by remember { mutableStateOf<GcodeHistoryEntry?>(null) }

    val pending = confirmDelete
    if (pending != null) {
        AlertDialog(
            onDismissRequest = { confirmDelete = null },
            title = { Text(stringResource(R.string.delete_this_g_code)) },
            text = {
                Text(
                    stringResource(R.string.br_sliced_from_confirm, pending.modelName, fileDate(pending.slicedAt)),
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    confirmDelete = null
                    vm.deleteGcodeFromHistory(pending)
                }) { Text(stringResource(R.string.delete)) }
            },
            dismissButton = {
                TextButton(onClick = { confirmDelete = null }) { Text(stringResource(R.string.keep)) }
            },
        )
    }

    if (history.isEmpty()) {
        EmptyShelf(
            icon = Icons.Filled.Print,
            title = stringResource(R.string.nothing_sliced_yet),
            body = stringResource(R.string.br_slice_to_file_here),
            action = stringResource(R.string.br_find_models) to onFindModels,
            compact = compact,
        )
    } else if (columns > 1) {
        LazyVerticalGrid(
            columns = GridCells.Fixed(columns),
            horizontalArrangement = Arrangement.spacedBy(14.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
            contentPadding = PaddingValues(bottom = 24.dp),
            modifier = Modifier.fillMaxSize(),
        ) {
            gridItems(history, key = { it.id }) { entry ->
                GcodeRow(
                    entry = entry,
                    onOpen = { vm.openGcodeFromHistory(entry) },
                    onShare = { vm.shareGcodeFromHistory(entry) },
                    onDelete = { confirmDelete = entry },
                )
            }
        }
    } else {
        LazyColumn(
            verticalArrangement = Arrangement.spacedBy(10.dp),
            modifier = Modifier.fillMaxWidth(),
        ) {
            items(history, key = { it.id }) { entry ->
                GcodeRow(
                    entry = entry,
                    onOpen = { vm.openGcodeFromHistory(entry) },
                    onShare = { vm.shareGcodeFromHistory(entry) },
                    onDelete = { confirmDelete = entry },
                )
            }
            item { Spacer(Modifier.height(24.dp)) }
        }
    }
}

/**
 * One archived slice. The profile it was cut for is not on this line: "Elegoo Centauri
 * Carbon 2 0 · 3.3 MB · Nov 22, 2026" truncates the date on a 1080dp-wide phone, and the
 * preview the row opens already names the profile.
 */
@Composable
private fun GcodeRow(
    entry: GcodeHistoryEntry,
    onOpen: () -> Unit,
    onShare: () -> Unit,
    onDelete: () -> Unit,
) {
    val missing = !File(entry.gcodePath).exists()
    FileRow(
        title = entry.modelName,
        detail =
            if (missing) {
                stringResource(R.string.br_file_missing)
            } else {
                "${fileSize(entry.sizeBytes)} · ${fileDate(entry.slicedAt)}"
            },
        detailColor =
            if (missing) {
                MaterialTheme.colorScheme.error
            } else {
                MaterialTheme.colorScheme.onSurfaceVariant
            },
        enabled = !missing,
        onClick = onOpen,
        onShare = if (!missing) onShare else null,
        onDelete = onDelete,
        leading = { FileTile(entry.thumbPath, Icons.Filled.Print) },
    )
}

/**
 * A file shelf's 60dp tile: the picture at [path] when there is one, otherwise a glyph for
 * the kind. Both shelves go through here, so a model and its g-code are drawn the same way
 * and decode the same way (small, so a list of ten costs ten tiles and not ten big bitmaps).
 */
@Composable
private fun FileTile(
    path: String?,
    icon: ImageVector = Icons.Filled.FolderOpen,
) {
    val shape = RoundedCornerShape(Radius.sm)
    val thumb: ImageBitmap? =
        remember(path) {
            path
                ?.takeIf { File(it).exists() }
                ?.let {
                    runCatching {
                        BitmapFactory
                            .decodeFile(it, BitmapFactory.Options().apply { inSampleSize = 4 })
                            ?.asImageBitmap()
                    }.getOrNull()
                }
        }
    Box(
        modifier =
            Modifier
                .size(60.dp)
                .clip(shape)
                .background(MaterialTheme.colorScheme.surfaceVariant),
        contentAlignment = Alignment.Center,
    ) {
        val img: ImageBitmap? = thumb
        if (img != null) {
            Image(
                bitmap = img,
                contentDescription = null,
                modifier = Modifier.fillMaxSize(),
                contentScale = ContentScale.Crop,
            )
        } else {
            Icon(
                icon,
                null,
                modifier = Modifier.size(22.dp),
                tint = MaterialTheme.colorScheme.primary,
            )
        }
    }
}

/** The "Photos" shelf: downloaded time-lapse videos + printer camera photos. */
@Composable
private fun CameraPhotos(
    vm: AppViewModel,
    savedTimelapses: List<AppViewModel.SavedTimelapse>,
    canBrowsePrinterTimelapses: Boolean,
    onBrowsePrinterTimelapses: () -> Unit,
    compact: Boolean = true,
) {
    val photos by vm.photos.collectAsStateWithLifecycle()
    var confirmDeleteVideo by remember { mutableStateOf<AppViewModel.SavedTimelapse?>(null) }

    LaunchedEffect(Unit) {
        vm.refreshSavedTimelapses()
    }

    val pendingVideo = confirmDeleteVideo
    if (pendingVideo != null) {
        AlertDialog(
            onDismissRequest = { confirmDeleteVideo = null },
            title = { Text(stringResource(R.string.tl_delete_local_title)) },
            text = { Text(stringResource(R.string.tl_delete_local_message, pendingVideo.title)) },
            confirmButton = {
                TextButton(
                    onClick = {
                        vm.deleteSavedTimelapse(pendingVideo)
                        confirmDeleteVideo = null
                    },
                ) {
                    Text(stringResource(R.string.delete), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmDeleteVideo = null }) {
                    Text(stringResource(R.string.keep))
                }
            },
        )
    }

    val hasVideos = savedTimelapses.isNotEmpty()
    val hasPhotos = photos.isNotEmpty()

    if (!hasPhotos && !hasVideos) {
        // Single symmetrical EmptyShelf matching the Models and G-code tabs.
        EmptyShelf(
            icon = Icons.Filled.PhotoLibrary,
            title = stringResource(R.string.tl_no_media_title),
            body =
                stringResource(
                    if (canBrowsePrinterTimelapses) R.string.tl_no_media_body
                    else R.string.take_one_with_the_shutter_on_the_printer_camera,
                ),
            action =
                if (canBrowsePrinterTimelapses) {
                    stringResource(R.string.tl_browse_printer) to onBrowsePrinterTimelapses
                } else {
                    null
                },
            compact = compact,
        )
    } else if (!hasVideos && !canBrowsePrinterTimelapses) {
        PhotosTab(vm = vm, modifier = Modifier.fillMaxSize())
    } else {
        PhotosTab(
            vm = vm,
            modifier = Modifier.fillMaxSize(),
            headerContent = {
                item(key = "timelapses_header", span = { GridItemSpan(maxLineSpan) }) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Icon(
                                Icons.Filled.VideoLibrary,
                                contentDescription = null,
                                modifier = Modifier.size(18.dp),
                                tint = MaterialTheme.colorScheme.primary,
                            )
                            Text(
                                stringResource(R.string.tl_sheet_title),
                                fontSize = 14.sp,
                                fontWeight = FontWeight.Bold,
                                color = MaterialTheme.colorScheme.onSurface,
                            )
                        }
                        if (canBrowsePrinterTimelapses && hasVideos) {
                            TextButton(
                                onClick = onBrowsePrinterTimelapses,
                                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp),
                            ) {
                                Text(
                                    stringResource(R.string.tl_from_printer),
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.SemiBold,
                                )
                            }
                        }
                    }
                }
                if (!hasVideos) {
                    item(key = "timelapses_browse_card", span = { GridItemSpan(maxLineSpan) }) {
                        val shape = RoundedCornerShape(Radius.md)
                        Row(
                            modifier =
                                Modifier
                                    .fillMaxWidth()
                                    .clip(shape)
                                    .background(MaterialTheme.colorScheme.surface.copy(alpha = 0.92f))
                                    .border(BorderStroke(1.dp, LanternGold.copy(alpha = 0.22f)), shape)
                                    .clickable(onClick = onBrowsePrinterTimelapses)
                                    .padding(12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            Box(
                                modifier =
                                    Modifier
                                        .size(60.dp)
                                        .clip(RoundedCornerShape(Radius.sm))
                                        .background(MaterialTheme.colorScheme.surfaceVariant),
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(
                                    Icons.Filled.VideoLibrary,
                                    contentDescription = null,
                                    modifier = Modifier.size(24.dp),
                                    tint = MaterialTheme.colorScheme.primary,
                                )
                            }
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                Text(
                                    stringResource(R.string.tl_browse_printer),
                                    fontSize = 15.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = MaterialTheme.colorScheme.onSurface,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                Text(
                                    stringResource(R.string.tl_row_subtitle),
                                    fontSize = 11.sp,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            Icon(
                                Icons.AutoMirrored.Filled.KeyboardArrowRight,
                                contentDescription = null,
                                modifier = Modifier.size(20.dp),
                                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                } else {
                    gridItems(
                        items = savedTimelapses,
                        key = { "tl:${it.path}" },
                        span = { GridItemSpan(maxLineSpan) },
                    ) { video ->
                        FileRow(
                            title = video.title,
                            detail = "${fileSize(video.sizeBytes)} · ${fileDate(video.savedAt)}",
                            onClick = { vm.playSavedTimelapse(video) },
                            onShare = { vm.shareSavedTimelapse(video) },
                            onDelete = { confirmDeleteVideo = video },
                            leading = {
                                Box(
                                    modifier =
                                        Modifier
                                            .size(60.dp)
                                            .clip(RoundedCornerShape(Radius.sm))
                                            .background(MaterialTheme.colorScheme.surfaceVariant),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Icon(
                                        Icons.Filled.PlayArrow,
                                        contentDescription = stringResource(R.string.tl_play),
                                        modifier = Modifier.size(28.dp),
                                        tint = MaterialTheme.colorScheme.primary,
                                    )
                                }
                            },
                        )
                    }
                }
                if (hasPhotos) {
                    item(key = "photos_header", span = { GridItemSpan(maxLineSpan) }) {
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Icon(
                                Icons.Filled.PhotoCamera,
                                contentDescription = null,
                                modifier = Modifier.size(18.dp),
                                tint = MaterialTheme.colorScheme.primary,
                            )
                            Text(
                                stringResource(R.string.br_shelf_photos),
                                fontSize = 14.sp,
                                fontWeight = FontWeight.Bold,
                                color = MaterialTheme.colorScheme.onSurface,
                            )
                        }
                    }
                }
            },
        )
    }
}

/** An empty shelf: icon, what would fill it, and the one tap that does. */
@Composable
private fun EmptyShelf(
    icon: ImageVector,
    title: String,
    body: String,
    action: Pair<String, () -> Unit>?,
    compact: Boolean = true,
) {
    Box(
        modifier =
            Modifier
                .fillMaxWidth()
                .padding(top = if (compact) 0.dp else 28.dp),
        contentAlignment = Alignment.TopCenter,
    ) {
        BrandCard(
            modifier =
                if (compact) {
                    Modifier.fillMaxWidth()
                } else {
                    Modifier.fillMaxWidth().widthIn(max = 480.dp)
                },
        ) {
            Column(
                modifier = Modifier.fillMaxWidth(),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Box(
                    modifier =
                        Modifier
                            .size(56.dp)
                            .clip(CircleShape)
                            .background(MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        icon,
                        null,
                        modifier = Modifier.size(26.dp),
                        tint = MaterialTheme.colorScheme.primary,
                    )
                }
                Text(
                    title,
                    fontSize = 16.sp,
                    fontWeight = FontWeight.Bold,
                    color = MaterialTheme.colorScheme.onSurface,
                )
                Text(
                    body,
                    fontSize = 13.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                )
                action?.let { (label, onClick) ->
                    BrandButton(
                        text = label,
                        onClick = onClick,
                        modifier =
                            if (compact) {
                                Modifier.fillMaxWidth()
                            } else {
                                Modifier.widthIn(min = 200.dp, max = 280.dp)
                            },
                        height = ButtonSize.Medium,
                    )
                }
            }
        }
    }
}

/** "1.4 MB" / "820 KB" — the size the file on this device actually is. */
internal fun fileSize(bytes: Long): String =
    when {
        bytes >= 1_048_576 -> String.format("%.1f MB", bytes / 1_048_576.0)
        bytes >= 1024 -> "${bytes / 1024} KB"
        else -> "$bytes B"
    }

/** "24 Oct 2026" — when the app took or downloaded it. */
private fun fileDate(millis: Long): String =
    java.text.DateFormat
        .getDateInstance(java.text.DateFormat.MEDIUM)
        .format(Date(millis))
