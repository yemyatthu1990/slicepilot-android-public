package world.yemyat.slicepilot

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * Keeps the app process and Wi-Fi transfer alive while downloading a time-lapse video from a
 * LAN printer, even when the user switches apps or locks the screen. Mirrors
 * [PrintForegroundService]'s Android 14+/15+ foreground-service safety rules.
 */
class TimelapseDownloadService : Service() {

    private var startedForeground = false
    private var wakeLock: PowerManager.WakeLock? = null
    private var currentTitle: String = ""
    private var currentPercent: Int? = null
    private val manager by lazy { NotificationManagerCompat.from(this) }

    companion object {
        private const val ACTION_START = "world.yemyat.slicepilot.timelapse.START"
        private const val ACTION_PROGRESS = "world.yemyat.slicepilot.timelapse.PROGRESS"
        private const val ACTION_FINISH = "world.yemyat.slicepilot.timelapse.FINISH"
        private const val ACTION_CLEAR = "world.yemyat.slicepilot.timelapse.CLEAR"

        private const val EX_TITLE = "title"
        private const val EX_PERCENT = "percent"

        private const val PROGRESS_CHANNEL_ID = "timelapse_download"
        private const val RESULT_CHANNEL_ID = "timelapse_download_result"
        private const val PROGRESS_NOTIFICATION_ID = 4401
        private const val RESULT_NOTIFICATION_ID = 4402
        private const val WAKELOCK_TAG = "SlicePilot:TimelapseDownload"
        private const val WAKELOCK_TIMEOUT_MS = 30L * 60 * 1000

        @Volatile
        private var active = false

        @Volatile
        private var startPending = false

        @Volatile
        private var fgsTimedOut = false

        fun start(context: Context, title: String) {
            fgsTimedOut = false
            active = true
            ensureChannels(context)
            runCatching { NotificationManagerCompat.from(context).cancel(RESULT_NOTIFICATION_ID) }
            val intent =
                Intent(context, TimelapseDownloadService::class.java)
                    .setAction(ACTION_START)
                    .putExtra(EX_TITLE, title)
            startServiceSafe(context, intent)
        }

        fun progress(context: Context, title: String, percent: Int?) {
            if (!active) return
            if (fgsTimedOut) {
                if (NotificationManagerCompat.from(context).areNotificationsEnabled()) {
                    runCatching {
                        NotificationManagerCompat.from(context)
                            .notify(PROGRESS_NOTIFICATION_ID, buildProgress(context, title, percent))
                    }
                }
                return
            }
            val intent =
                Intent(context, TimelapseDownloadService::class.java)
                    .setAction(ACTION_PROGRESS)
                    .putExtra(EX_TITLE, title)
                    .putExtra(EX_PERCENT, percent ?: -1)
            runCatching { context.startService(intent) }
        }

        fun finish(context: Context, title: String) {
            active = false
            ensureChannels(context)
            if (startPending) {
                val intent =
                    Intent(context, TimelapseDownloadService::class.java)
                        .setAction(ACTION_FINISH)
                        .putExtra(EX_TITLE, title)
                runCatching { context.startService(intent) }
                return
            }
            runCatching { context.stopService(Intent(context, TimelapseDownloadService::class.java)) }
            runCatching { NotificationManagerCompat.from(context).cancel(PROGRESS_NOTIFICATION_ID) }
            notifyFinished(context, title)
        }

        fun clear(context: Context) {
            active = false
            if (startPending) {
                val intent = Intent(context, TimelapseDownloadService::class.java).setAction(ACTION_CLEAR)
                runCatching { context.startService(intent) }
                return
            }
            runCatching { context.stopService(Intent(context, TimelapseDownloadService::class.java)) }
            runCatching { NotificationManagerCompat.from(context).cancel(PROGRESS_NOTIFICATION_ID) }
        }

        private fun startServiceSafe(context: Context, intent: Intent) {
            val wasPending = startPending
            try {
                if (!notificationsUsable(context)) {
                    context.startService(intent)
                    return
                }
                startPending = true
                ContextCompat.startForegroundService(context, intent)
            } catch (_: Exception) {
                startPending = wasPending
            }
        }

        private fun ensureChannels(context: Context) {
            val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            mgr.createNotificationChannel(
                NotificationChannel(
                    PROGRESS_CHANNEL_ID,
                    context.getString(R.string.tl_notif_channel),
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
            mgr.createNotificationChannel(
                NotificationChannel(
                    RESULT_CHANNEL_ID,
                    context.getString(R.string.tl_notif_channel),
                    NotificationManager.IMPORTANCE_DEFAULT,
                ),
            )
        }

        private fun notificationsUsable(context: Context): Boolean {
            val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) return false
            if (mgr.getNotificationChannel(PROGRESS_CHANNEL_ID) == null) ensureChannels(context)
            val importance =
                mgr.getNotificationChannel(PROGRESS_CHANNEL_ID)?.importance
                    ?: NotificationManager.IMPORTANCE_LOW
            return importance != NotificationManager.IMPORTANCE_NONE
        }

        private fun openAppIntent(context: Context, requestCode: Int): PendingIntent =
            PendingIntent.getActivity(
                context,
                requestCode,
                Intent(context, MainActivity::class.java).addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP,
                ),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

        private fun buildProgress(context: Context, title: String, percent: Int?): Notification {
            val body =
                if (percent != null && percent in 0..100) {
                    "$title · $percent%"
                } else {
                    title
                }
            return NotificationCompat.Builder(context, PROGRESS_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_launcher_foreground)
                .setContentTitle(context.getString(R.string.tl_notif_downloading))
                .setContentText(body)
                .setProgress(100, percent?.coerceIn(0, 100) ?: 0, percent == null)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setCategory(NotificationCompat.CATEGORY_PROGRESS)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .setContentIntent(openAppIntent(context, 4401))
                .build()
        }

        private fun notifyFinished(context: Context, title: String) {
            val nm = NotificationManagerCompat.from(context)
            if (!nm.areNotificationsEnabled()) return
            val n =
                NotificationCompat.Builder(context, RESULT_CHANNEL_ID)
                    .setSmallIcon(R.drawable.ic_launcher_foreground)
                    .setContentTitle(context.getString(R.string.tl_notif_downloaded))
                    .setContentText(title)
                    .setAutoCancel(true)
                    .setContentIntent(openAppIntent(context, 4402))
                    .build()
            runCatching { nm.notify(RESULT_NOTIFICATION_ID, n) }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> {
                startPending = false
                currentTitle = intent.getStringExtra(EX_TITLE).orEmpty()
                currentPercent = null
                if (!active) {
                    stopStaleForeground(startId)
                    return START_NOT_STICKY
                }
                beginForeground()
                refresh()
            }

            ACTION_PROGRESS -> {
                if (!active) {
                    stopStaleForeground(startId)
                    return START_NOT_STICKY
                }
                currentTitle = intent.getStringExtra(EX_TITLE).orEmpty().ifBlank { currentTitle }
                val pct = intent.getIntExtra(EX_PERCENT, -1)
                currentPercent = pct.takeIf { it in 0..100 }
                refresh()
            }

            ACTION_FINISH -> {
                startPending = false
                val title = intent.getStringExtra(EX_TITLE).orEmpty().ifBlank { currentTitle }
                if (!startedForeground && notificationsUsable(this)) {
                    beginForeground()
                }
                endForeground()
                manager.cancel(PROGRESS_NOTIFICATION_ID)
                notifyFinished(this, title)
                stopSelf()
            }

            ACTION_CLEAR -> {
                startPending = false
                stopStaleForeground(startId)
            }
        }
        return START_NOT_STICKY
    }

    private fun stopStaleForeground(startId: Int) {
        if (!startedForeground && notificationsUsable(this)) {
            beginForeground()
        }
        endForeground()
        manager.cancel(PROGRESS_NOTIFICATION_ID)
        stopSelf(startId)
    }

    private fun beginForeground() {
        if (startedForeground || !notificationsUsable(this)) return
        ensureChannels(this)
        ServiceCompat.startForeground(
            this,
            PROGRESS_NOTIFICATION_ID,
            buildProgress(this, currentTitle, currentPercent),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
        )
        startedForeground = true
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock =
            pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, WAKELOCK_TAG).apply {
                acquire(WAKELOCK_TIMEOUT_MS)
            }
    }

    private fun endForeground() {
        if (startedForeground) {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            startedForeground = false
        }
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    private fun refresh() {
        if (manager.areNotificationsEnabled()) {
            runCatching {
                manager.notify(PROGRESS_NOTIFICATION_ID, buildProgress(this, currentTitle, currentPercent))
            }
        }
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        fgsTimedOut = true
        endForeground()
        stopSelf()
    }

    override fun onDestroy() {
        endForeground()
        super.onDestroy()
    }
}
