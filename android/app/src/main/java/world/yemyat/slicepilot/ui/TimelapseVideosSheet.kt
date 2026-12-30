package world.yemyat.slicepilot.ui

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.util.LruCache
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.DeleteOutline
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Movie
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Save
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.Videocam
import androidx.compose.material.icons.filled.Wifi
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.Request
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.cloud.PrinterProtocol
import world.yemyat.slicepilot.cloud.SharedHttpClient
import world.yemyat.slicepilot.cloud.TimelapseVideo
import world.yemyat.slicepilot.cloud.TimelapseVideoState
import world.yemyat.slicepilot.ui.theme.BrandButton
import world.yemyat.slicepilot.ui.theme.BrandCard
import world.yemyat.slicepilot.ui.theme.ButtonRole
import world.yemyat.slicepilot.ui.theme.ButtonSize
import world.yemyat.slicepilot.ui.theme.LanternGold
import world.yemyat.slicepilot.ui.theme.MossGreen
import world.yemyat.slicepilot.ui.theme.Radius
import java.io.File
import java.text.DateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.TimeUnit

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun TimelapseVideosSheet(
    vm: AppViewModel,
    onDismiss: () -> Unit,
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val videos by vm.timelapseVideos.collectAsStateWithLifecycle()
    val loading by vm.timelapseLoading.collectAsStateWithLifecycle()
    val error by vm.timelapseError.collectAsStateWithLifecycle()
    val busyId by vm.timelapseBusyId.collectAsStateWithLifecycle()
    val downloadProgress by vm.timelapseDownloadProgress.collectAsStateWithLifecycle()
    val localFiles by vm.timelapseLocalFiles.collectAsStateWithLifecycle()
    val message by vm.timelapseMessage.collectAsStateWithLifecycle()
    val capabilities by vm.timelapseCapabilities.collectAsStateWithLifecycle()
    val printer by vm.selectedPrinterState.collectAsStateWithLifecycle()
    val status by vm.printStatus.collectAsStateWithLifecycle()

    var pendingDelete by remember { mutableStateOf<TimelapseVideo?>(null) }

    val protocol = printer?.lanPrinter?.protocol
    val showBusyDownloadNotice =
        status?.printing == true &&
            (protocol == PrinterProtocol.CC2_MQTT || protocol == PrinterProtocol.CC1_SDCP)

    LaunchedEffect(printer?.id, printer?.isLocal, printer?.ip) {
        vm.clearTimelapseMessage()
        if (printer?.isLocal == true) {
            vm.refreshTimelapseVideos()
        }
    }

    val thumbApiKey = remember(printer?.id, printer?.ip) { vm.timelapseThumbnailApiKey() }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
    ) {
        Column(
            modifier =
                Modifier
                    .fillMaxWidth()
                    .navigationBarsPadding()
                    .padding(horizontal = 20.dp)
                    .padding(bottom = 20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    stringResource(R.string.tl_sheet_title),
                    fontSize = 20.sp,
                    fontWeight = FontWeight.Bold,
                    color = MaterialTheme.colorScheme.onSurface,
                    modifier = Modifier.weight(1f),
                )
                if (!capabilities.cloudModeOnly) {
                    IconButton(
                        onClick = { vm.refreshTimelapseVideos() },
                        enabled = !loading && busyId == null,
                    ) {
                        Icon(
                            Icons.Filled.Refresh,
                            contentDescription = stringResource(R.string.tl_refresh),
                        )
                    }
                }
                IconButton(onClick = onDismiss) {
                    Icon(
                        Icons.Filled.Close,
                        contentDescription = stringResource(R.string.close),
                    )
                }
            }

            if (showBusyDownloadNotice) {
                TimelapseInfoBanner(stringResource(R.string.tl_busy_while_printing))
            }

            if (!capabilities.canDownload && capabilities.canList) {
                TimelapseInfoBanner(stringResource(R.string.tl_anycubic_no_lan_download))
            }

            message?.let { msg ->
                Surface(
                    shape = RoundedCornerShape(Radius.sm),
                    color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.7f),
                    border = BorderStroke(1.dp, LanternGold.copy(alpha = 0.3f)),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            msg,
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.onSurface,
                            modifier = Modifier.weight(1f),
                        )
                        TextButton(onClick = { vm.clearTimelapseMessage() }) {
                            Text(stringResource(R.string.ok), fontSize = 12.sp)
                        }
                    }
                }
            }

            when {
                capabilities.cloudModeOnly || printer?.isLocal == false -> {
                    BrandCard(modifier = Modifier.fillMaxWidth()) {
                        Column(
                            modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Icon(
                                Icons.Filled.Wifi,
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.primary,
                                modifier = Modifier.size(28.dp),
                            )
                            Text(
                                stringResource(R.string.tl_cloud_only_title),
                                fontSize = 15.sp,
                                fontWeight = FontWeight.SemiBold,
                                textAlign = TextAlign.Center,
                            )
                            Text(
                                stringResource(R.string.tl_cloud_only_body),
                                fontSize = 12.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                textAlign = TextAlign.Center,
                            )
                        }
                    }
                }

                loading && videos.isEmpty() -> {
                    Box(
                        modifier = Modifier.fillMaxWidth().padding(vertical = 36.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            CircularProgressIndicator(modifier = Modifier.size(28.dp))
                            Text(
                                stringResource(R.string.tl_loading),
                                fontSize = 13.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                }

                error != null && videos.isEmpty() -> {
                    BrandCard(modifier = Modifier.fillMaxWidth()) {
                        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                            Text(
                                error ?: "",
                                fontSize = 13.sp,
                                color = MaterialTheme.colorScheme.error,
                            )
                            BrandButton(
                                text = stringResource(R.string.try_again),
                                onClick = { vm.refreshTimelapseVideos() },
                                role = ButtonRole.Secondary,
                                height = ButtonSize.Medium,
                            )
                        }
                    }
                }

                videos.isEmpty() -> {
                    BrandCard(modifier = Modifier.fillMaxWidth()) {
                        Column(
                            modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Icon(
                                Icons.Filled.Videocam,
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.size(28.dp),
                            )
                            Text(
                                stringResource(R.string.tl_empty_title),
                                fontSize = 15.sp,
                                fontWeight = FontWeight.SemiBold,
                            )
                            Text(
                                stringResource(R.string.tl_empty_hint),
                                fontSize = 12.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                }

                else -> {
                    LazyColumn(
                        modifier = Modifier.fillMaxWidth().heightIn(max = 460.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        items(videos, key = { it.id }) { video ->
                            val isBusy = busyId == video.id
                            val anyBusy = busyId != null
                            val localPath = localFiles[video.id]
                            val isDownloaded = localPath != null
                            TimelapseVideoRow(
                                video = video,
                                localPath = localPath,
                                thumbApiKey = thumbApiKey,
                                isDownloaded = isDownloaded,
                                isBusy = isBusy,
                                anyBusy = anyBusy,
                                progress = if (isBusy) downloadProgress else null,
                                onRender = { vm.renderTimelapseVideo(video) },
                                onDownload = { vm.downloadTimelapseVideo(video) },
                                onPlay = { vm.playTimelapseVideo(video) },
                                onSave = { vm.saveTimelapseToGallery(video) },
                                onShare = { vm.shareTimelapseVideo(video) },
                                onDelete = { pendingDelete = video },
                            )
                        }
                    }
                }
            }
        }
    }

    pendingDelete?.let { target ->
        AlertDialog(
            onDismissRequest = { pendingDelete = null },
            title = { Text(stringResource(R.string.tl_delete_confirm_title)) },
            text = { Text(stringResource(R.string.tl_delete_confirm_body, target.title)) },
            confirmButton = {
                TextButton(
                    onClick = {
                        pendingDelete = null
                        vm.deleteTimelapseVideo(target)
                    },
                ) {
                    Text(stringResource(R.string.delete), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingDelete = null }) {
                    Text(stringResource(R.string.cancel))
                }
            },
        )
    }
}

@Composable
private fun TimelapseInfoBanner(text: String) {
    Surface(
        shape = RoundedCornerShape(Radius.sm),
        color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.6f),
        border = BorderStroke(1.dp, LanternGold.copy(alpha = 0.25f)),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Icon(
                Icons.Filled.Info,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(16.dp),
            )
            Text(
                text,
                fontSize = 12.sp,
                lineHeight = 16.sp,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

@Composable
private fun TimelapseVideoRow(
    video: TimelapseVideo,
    localPath: String?,
    thumbApiKey: String,
    isDownloaded: Boolean,
    isBusy: Boolean,
    anyBusy: Boolean,
    progress: Float?,
    onRender: () -> Unit,
    onDownload: () -> Unit,
    onPlay: () -> Unit,
    onSave: () -> Unit,
    onShare: () -> Unit,
    onDelete: () -> Unit,
) {
    BrandCard(
        modifier = Modifier.fillMaxWidth(),
        contentPadding = 14.dp,
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                VideoThumbnailBox(
                    localPath = localPath,
                    remoteThumbnailUrl = video.thumbnailUrl,
                    apiKey = thumbApiKey,
                    size = 52.dp,
                    showPlayOverlay = isDownloaded,
                    accentTint = if (isDownloaded) MossGreen else MaterialTheme.colorScheme.primary,
                )
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(
                        video.title,
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    val dateTime = formatTimestamp(video.timestampSec)
                    if (dateTime != null) {
                        Text(
                            dateTime,
                            fontSize = 11.sp,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    val meta =
                        listOfNotNull(
                            video.sizeBytes?.let { formatBytes(it) },
                            video.durationSec?.let { formatDuration(it) },
                            video.printDurationSec?.let { stringResource(R.string.tl_print_duration, formatPrintDuration(it)) },
                            when {
                                isDownloaded -> stringResource(R.string.tl_badge_downloaded)
                                video.state == TimelapseVideoState.NEEDS_RENDER -> stringResource(R.string.tl_badge_needs_render)
                                video.state == TimelapseVideoState.RENDERING -> stringResource(R.string.tl_badge_rendering)
                                video.state == TimelapseVideoState.PRINTER_ONLY -> stringResource(R.string.tl_badge_printer_only)
                                else -> null
                            },
                        ).joinToString(" · ")
                    if (meta.isNotEmpty()) {
                        Text(
                            meta,
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                if (video.canDelete) {
                    IconButton(
                        onClick = onDelete,
                        enabled = !anyBusy,
                        modifier = Modifier.size(34.dp),
                    ) {
                        Icon(
                            Icons.Filled.DeleteOutline,
                            contentDescription = stringResource(R.string.delete),
                            tint = MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }
            }

            if (isBusy) {
                if (progress != null) {
                    LinearProgressIndicator(
                        progress = { progress },
                        modifier = Modifier.fillMaxWidth().height(4.dp),
                    )
                } else {
                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth().height(4.dp))
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                when {
                    video.state == TimelapseVideoState.NEEDS_RENDER -> {
                        OutlinedButton(
                            onClick = onRender,
                            enabled = !anyBusy,
                        ) {
                            Text(
                                if (isBusy) stringResource(R.string.tl_rendering) else stringResource(R.string.tl_render_mp4),
                                fontSize = 12.sp,
                            )
                        }
                    }
                    video.state == TimelapseVideoState.RENDERING -> {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp)
                            Text(
                                stringResource(R.string.tl_rendering),
                                fontSize = 12.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                    video.state == TimelapseVideoState.PRINTER_ONLY -> {
                        // Info banner already explains USB / Anycubic app export; delete icon sits top-right.
                    }
                    isDownloaded -> {
                        OutlinedButton(onClick = onPlay, enabled = !anyBusy) {
                            Icon(Icons.Filled.PlayArrow, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.size(4.dp))
                            Text(stringResource(R.string.tl_play), fontSize = 12.sp)
                        }
                        OutlinedButton(onClick = onSave, enabled = !anyBusy) {
                            Icon(Icons.Filled.Save, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.size(4.dp))
                            Text(stringResource(R.string.tl_save), fontSize = 12.sp)
                        }
                        IconButton(onClick = onShare, enabled = !anyBusy, modifier = Modifier.size(36.dp)) {
                            Icon(
                                Icons.Filled.Share,
                                contentDescription = stringResource(R.string.share),
                                modifier = Modifier.size(18.dp),
                            )
                        }
                    }
                    else -> {
                        OutlinedButton(
                            onClick = onDownload,
                            enabled = !anyBusy,
                        ) {
                            Icon(Icons.Filled.Download, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.size(4.dp))
                            Text(
                                if (isBusy) stringResource(R.string.tl_downloading) else stringResource(R.string.tl_download),
                                fontSize = 12.sp,
                            )
                        }
                    }
                }
            }
        }
    }
}

private fun formatBytes(bytes: Long): String =
    when {
        bytes >= 1_000_000_000L -> String.format(Locale.getDefault(), "%.1f GB", bytes / 1_000_000_000.0)
        bytes >= 1_000_000L -> String.format(Locale.getDefault(), "%.1f MB", bytes / 1_000_000.0)
        bytes >= 1_000L -> String.format(Locale.getDefault(), "%.0f KB", bytes / 1_000.0)
        else -> "$bytes B"
    }

private fun formatDuration(seconds: Int): String {
    val m = seconds / 60
    val s = seconds % 60
    return String.format(Locale.getDefault(), "%d:%02d", m, s)
}

private fun formatPrintDuration(seconds: Int): String {
    val h = seconds / 3600
    val m = (seconds % 3600) / 60
    return when {
        h > 0 && m > 0 -> "${h}h ${m}m"
        h > 0 -> "${h}h"
        m > 0 -> "${m}m"
        else -> "${seconds}s"
    }
}

private fun formatTimestamp(epochSec: Long?): String? {
    // Ignore relative/uptime timestamps (e.g. unsynced printer clock near 1970).
    if (epochSec == null || epochSec < 1_000_000_000L) return null
    val millis = if (epochSec > 10_000_000_000L) epochSec else epochSec * 1000L
    return runCatching {
        DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(millis))
    }.getOrNull()
}

private object TimelapseThumbCache {
    private val cache = LruCache<String, Bitmap>(24)
    private val http by lazy {
        SharedHttpClient.base.newBuilder()
            .connectTimeout(5, TimeUnit.SECONDS)
            .readTimeout(10, TimeUnit.SECONDS)
            .build()
    }

    fun get(key: String): Bitmap? = cache.get(key)

    fun extractLocalFrame(path: String): Bitmap? {
        cache.get(path)?.let { return it }
        val file = File(path)
        if (!file.exists() || file.length() == 0L) return null
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(path)
            val raw =
                retriever.getFrameAtTime(500_000L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                    ?: retriever.getFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                    ?: return null
            val scaled = scaleDown(raw, 240)
            if (scaled !== raw) raw.recycle()
            cache.put(path, scaled)
            scaled
        } catch (_: Exception) {
            null
        } finally {
            runCatching { retriever.release() }
        }
    }

    fun fetchRemoteThumbnail(url: String, apiKey: String): Bitmap? {
        cache.get(url)?.let { return it }
        return try {
            val req =
                Request.Builder()
                    .url(url)
                    .apply { if (apiKey.isNotBlank()) header("X-Api-Key", apiKey) }
                    .build()
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return null
                val bytes = resp.body?.bytes() ?: return null
                if (bytes.isEmpty() || bytes.size > 2 * 1024 * 1024) return null
                val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
                val maxSide = maxOf(opts.outWidth, opts.outHeight)
                val sample = if (maxSide > 240) (maxSide / 240).coerceAtLeast(1) else 1
                val decoded =
                    BitmapFactory.decodeByteArray(
                        bytes,
                        0,
                        bytes.size,
                        BitmapFactory.Options().apply { inSampleSize = sample },
                    ) ?: return null
                cache.put(url, decoded)
                decoded
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun scaleDown(src: Bitmap, maxDim: Int): Bitmap {
        val w = src.width
        val h = src.height
        val max = maxOf(w, h)
        if (max <= maxDim || w <= 0 || h <= 0) return src
        val ratio = maxDim.toFloat() / max.toFloat()
        return Bitmap.createScaledBitmap(src, (w * ratio).toInt().coerceAtLeast(1), (h * ratio).toInt().coerceAtLeast(1), true)
    }
}

@Composable
internal fun VideoThumbnailBox(
    localPath: String? = null,
    remoteThumbnailUrl: String? = null,
    apiKey: String = "",
    size: Dp = 60.dp,
    showPlayOverlay: Boolean = true,
    accentTint: Color = MaterialTheme.colorScheme.primary,
) {
    val thumb by produceState<Bitmap?>(
        initialValue = localPath?.let { TimelapseThumbCache.get(it) } ?: remoteThumbnailUrl?.let { TimelapseThumbCache.get(it) },
        key1 = localPath,
        key2 = remoteThumbnailUrl,
        key3 = apiKey,
    ) {
        value =
            withContext(Dispatchers.IO) {
                (localPath?.let { TimelapseThumbCache.extractLocalFrame(it) })
                    ?: (remoteThumbnailUrl?.let { TimelapseThumbCache.fetchRemoteThumbnail(it, apiKey) })
            }
    }
    Box(
        modifier =
            Modifier
                .size(size)
                .clip(RoundedCornerShape(Radius.sm))
                .background(MaterialTheme.colorScheme.surfaceVariant),
        contentAlignment = Alignment.Center,
    ) {
        val bmp = thumb
        if (bmp != null) {
            Image(
                bitmap = bmp.asImageBitmap(),
                contentDescription = null,
                modifier = Modifier.fillMaxSize(),
                contentScale = ContentScale.Crop,
            )
            if (showPlayOverlay) {
                Box(
                    modifier =
                        Modifier
                            .size(24.dp)
                            .clip(CircleShape)
                            .background(Color.Black.copy(alpha = 0.55f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        Icons.Filled.PlayArrow,
                        contentDescription = stringResource(R.string.tl_play),
                        modifier = Modifier.size(16.dp),
                        tint = Color.White,
                    )
                }
            }
        } else {
            Icon(
                if (showPlayOverlay) Icons.Filled.PlayArrow else Icons.Filled.Movie,
                contentDescription = if (showPlayOverlay) stringResource(R.string.tl_play) else null,
                modifier = Modifier.size(if (showPlayOverlay) 26.dp else 22.dp),
                tint = accentTint,
            )
        }
    }
}
