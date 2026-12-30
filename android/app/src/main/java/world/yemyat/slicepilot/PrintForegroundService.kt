package world.yemyat.slicepilot

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.PowerManager
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import world.yemyat.slicepilot.cloud.PrintJobState
import world.yemyat.slicepilot.cloud.PrintStatus

/**
 * Stateful policy mapping a monitored print session's [PrintStatus] stream to notification actions.
 *
 * Prevents three real-world bugs on Centauri Carbon 2 / Android 14+:
 * 1. Printer jumping straight to [PrintJobState.IDLE] on finish (or returning to standby between
 *    polls) previously kept the foreground service alive showing "Starting print…".
 * 2. Temperature-only status ticks while idle or printing previously called `notify()` every
 *    second, immediately resurrecting a swiped-away notification.
 * 3. A restored persisted session waking up after the print already finished previously revived a
 *    stale "Starting print…" notification instead of clearing the session.
 *
 * And with the printer or the phone off the network the last percentage would stay there as if it were
 * still true: see [onSilence].
 */
internal class PrintNotificationTracker(
    private val graceMs: Long = 45_000L,
    private val silentMs: Long = 5 * 60_000L,
    private val giveUpMs: Long = 12 * 3_600_000L,
) {
    sealed interface Action {
        data object Ignore : Action
        data object Update : Action
        data class Finish(val text: String) : Action
        data object Clear : Action
    }

    private var active = false
    private var justStarted = false
    private var startedAtMs = 0L
    private var sawActiveState = false
    private var lastActiveState: PrintJobState? = null
    private var lastRenderedKey: String? = null

    /** When the printer was last heard, and how long the print still took by then. */
    private var heardAtMs = 0L
    private var leftMs = 0L

    fun begin(justStarted: Boolean, nowMs: Long) {
        active = true
        this.justStarted = justStarted
        startedAtMs = nowMs
        sawActiveState = false
        lastActiveState = null
        lastRenderedKey = null
        heardAtMs = nowMs
        leftMs = 0L
    }

    fun reset() {
        active = false
        justStarted = false
        startedAtMs = 0L
        sawActiveState = false
        lastActiveState = null
        lastRenderedKey = null
    }

    fun onStatus(printer: String, status: PrintStatus, nowMs: Long): Action {
        if (!active) return Action.Ignore
        val state = status.state

        if (state.isTerminal) {
            val text = when (state) {
                PrintJobState.COMPLETED -> AppStrings.get(R.string.ui_print_completed)
                PrintJobState.STOPPED -> AppStrings.get(R.string.ui_print_stopped)
                else -> AppStrings.get(R.string.ui_printer_reported_error)
            }
            reset()
            return Action.Finish(text)
        }

        if (state == PrintJobState.IDLE) {
            if (!status.live) return Action.Ignore
            return when {
                sawActiveState -> {
                    val text = if (lastActiveState == PrintJobState.STOPPING) {
                        AppStrings.get(R.string.ui_print_stopped)
                    } else {
                        AppStrings.get(R.string.ui_print_completed)
                    }
                    reset()
                    Action.Finish(text)
                }
                !justStarted || (nowMs - startedAtMs) >= graceMs -> {
                    reset()
                    Action.Clear
                }
                else -> Action.Ignore
            }
        }

        if (state == PrintJobState.CONNECTING) {
            // Never regress an already-active print notification back to "Connecting…",
            // and never post a notification for a restored session until the printer confirms
            // a job is actually running.
            if (sawActiveState || !justStarted) return Action.Ignore
            val key = "$printer|CONNECTING"
            if (key == lastRenderedKey) return Action.Ignore
            lastRenderedKey = key
            return Action.Update
        }

        // Active print states: PRINTING, PAUSED, PAUSING, RESUMING, STOPPING.
        sawActiveState = true
        justStarted = false
        lastActiveState = state
        heardAtMs = nowMs
        leftMs = (status.remainingSec ?: 0) * 1000L
        val remainingBucket = (status.remainingSec ?: -1).let { if (it <= 0) -1 else it / 60 }
        val key = "$printer|${state.name}|${status.isLeveling}|${status.progress}|${status.currentLayer}|${status.totalLayer}|$remainingBucket"
        if (key == lastRenderedKey) return Action.Ignore
        lastRenderedKey = key
        return Action.Update
    }

    /**
     * To be called every minute. Without a new status for [silentMs], [Action.Update] is for saying that the app
     * is looking for the printer; the next status takes over again. [Action.Clear] comes [giveUpMs] after the
     * print must have ended: that late, so that a phone which gets home hours later still tells how it went.
     */
    fun onSilence(nowMs: Long): Action {
        if (!active) return Action.Ignore
        val silence = nowMs - heardAtMs
        if (silence >= leftMs + giveUpMs) {
            reset()
            return Action.Clear
        }
        // A paused print has nothing new to tell.
        if (silence < silentMs || !sawActiveState || lastActiveState == PrintJobState.PAUSED) return Action.Ignore
        if (lastRenderedKey == SILENT_KEY) return Action.Ignore
        lastRenderedKey = SILENT_KEY
        return Action.Update
    }

    private companion object {
        const val SILENT_KEY = "SILENT"
    }
}

/**
 * Keeps the app process alive while a print is running (the monitor's MQTT/RTM clients live in
 * this process, so Android suspending the app would freeze live progress) and mirrors the print
 * status into a persistent notification: percent, layer, time remaining, plus Pause/Resume/Stop
 * actions. Tapping the notification opens the print monitor screen — restoring a monitor
 * session even in a fresh process via [AppViewModel.openPrintMonitor].
 *
 * The print job runs on the printer; this service never gates it, only observes and controls.
 * Before that, while the print is on its way to the printer, it keeps the upload going: see [startSending].
 */
class PrintForegroundService : Service() {

    private var last: PrintNotificationState? = null
    private var printerName: String = "Printer"
    private var startedForeground = false

    /** Control actions tapped on the notification; the AppViewModel acts on them. */
    companion object {
        const val ACTION_SENDING = "world.yemyat.slicepilot.print.SENDING"
        const val ACTION_START = "world.yemyat.slicepilot.print.START"
        const val ACTION_UPDATE = "world.yemyat.slicepilot.print.UPDATE"
        const val ACTION_FINISH = "world.yemyat.slicepilot.print.FINISH"
        const val ACTION_CLEAR = "world.yemyat.slicepilot.print.CLEAR"
        const val ACTION_PAUSE = "world.yemyat.slicepilot.print.PAUSE"
        const val ACTION_RESUME = "world.yemyat.slicepilot.print.RESUME"
        const val ACTION_STOP = "world.yemyat.slicepilot.print.STOP"

        /** MainActivity extra carrying a control action when no ViewModel collects [commands]. */
        const val EXTRA_PRINT_ACTION = "print_action"

        private const val RESULT_CHANNEL_ID = "print_result"
        private const val PROGRESS_CHANNEL_ID = "print_progress"
        private const val PROGRESS_NOTIFICATION_ID = 4301
        private const val RESULT_NOTIFICATION_ID = 4302
        private const val SEND_FAILED_NOTIFICATION_ID = 4303
        private const val SENDING_UPDATE_MS = 500L
        private const val WAKELOCK_TAG = "SlicePilot:Print"
        private const val WAKELOCK_TIMEOUT_MS = 24L * 60 * 60 * 1000
        private const val WITHOUT_SERVICE_MS = 30L * 60 * 1000

        val commands = MutableSharedFlow<String>(extraBufferCapacity = 8)

        /**
         * Set when Android 15+ enforces the 6-hour dataSync foreground-service timeout via
         * [onTimeout]. While set, live status updates keep refreshing the notification directly
         * without re-starting a foreground service into an exhausted quota.
         */
        @Volatile
        private var fgsTimedOut = false

        /** The printer and status of the last [notifyStatus]. */
        private var lastStatus: Pair<String, PrintStatus>? = null

        private val jobs = PrintServiceJobs()

        /** Not 0 while a print is followed and shown in the notification. */
        internal val printSession: StateFlow<Long> get() = jobs.sessions

        /**
         * True from startForegroundService() until the service has handled that start. Android kills
         * the app when a service is stopped in between, so [finish] and [clear] leave it running then:
         * its session is over, which makes it end itself as soon as it comes up.
         */
        @Volatile
        private var startPending = false

        private fun stopService(context: Context) {
            if (startPending) return
            runCatching { context.stopService(Intent(context, PrintForegroundService::class.java)) }
        }

        /** Ends the service and its notification, unless another print still needs them. */
        private fun stopIfUnused(context: Context) {
            if (!jobs.none) return
            stopService(context)
            runCatching { NotificationManagerCompat.from(context).cancel(PROGRESS_NOTIFICATION_ID) }
        }

        /**
         * Keeps the app going while a print is on its way to [printer], also when it is left or the phone is
         * locked: 5 seconds after that, Android cuts the network of an app without a foreground service.
         * Works with notifications turned off too, the user just does not see it.
         * Returns the id for [updateSending] and [endSending].
         */
        fun startSending(context: Context, printer: String, text: String): Long {
            fgsTimedOut = false
            val id = jobs.startSending(printer, text)
            ensureChannel(context)
            cancelSendFailed(context)
            startService(context, Intent(context, PrintForegroundService::class.java).setAction(ACTION_SENDING))
            return id
        }

        /** The print is at another step now; the service picks it up from [jobs]. */
        fun updateSending(id: Long, text: String, percent: Int?) = jobs.updateSending(id, text, percent)

        /** The print is not on its way any more. Does nothing when it was started: [start] has taken over then. */
        fun endSending(context: Context, id: Long) {
            if (!jobs.stopSending(id)) return
            stopIfUnused(context)
            // Back to the previous print, which is still running.
            if (!jobs.none) startService(context, Intent(context, PrintForegroundService::class.java).setAction(ACTION_SENDING))
        }

        /** Tells the user who is not looking at the app that the print is not on its way any more. */
        fun notifySendFailed(context: Context, title: String, text: String) {
            ensureChannel(context)
            val nm = NotificationManagerCompat.from(context)
            if (!nm.areNotificationsEnabled()) return
            val n = NotificationCompat.Builder(context, RESULT_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_launcher_foreground)
                .setContentTitle(title)
                .setContentText(text)
                .setStyle(NotificationCompat.BigTextStyle().bigText(text))
                .setAutoCancel(true)
                .setContentIntent(openApp(context))
                .build()
            runCatching { nm.notify(SEND_FAILED_NOTIFICATION_ID, n) }
        }

        fun cancelSendFailed(context: Context) {
            runCatching { NotificationManagerCompat.from(context).cancel(SEND_FAILED_NOTIFICATION_ID) }
        }

        /** Opens the app where it was left. */
        private fun openApp(context: Context): PendingIntent =
            PendingIntent.getActivity(
                context,
                // Its own request code: with a shared one it would carry the other notifications' extras.
                4303,
                Intent(context, MainActivity::class.java)
                    .addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                            Intent.FLAG_ACTIVITY_SINGLE_TOP,
                    ),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

        /** Ensure a session token exists for a restored session once an active print is confirmed. */
        fun ensureSession() = jobs.ensureWatching()

        /** Begin monitoring print [printer] with a live progress notification. */
        fun start(context: Context, printer: String) {
            fgsTimedOut = false
            val session = jobs.startWatching()
            ensureChannel(context)
            startService(
                context,
                Intent(context, PrintForegroundService::class.java)
                    .setAction(ACTION_START)
                    .putExtra(EX_SESSION, session)
                    .putExtra(EX_PRINTER, printer),
            )
        }

        /** Mirror a live status update into the progress notification. */
        fun notifyStatus(context: Context, printer: String, st: PrintStatus) {
            val session = jobs.session
            if (session == 0L) return
            lastStatus = printer to st
            ensureChannel(context)
            if (fgsTimedOut) {
                if (!isSwipedAway(context)) postDirectStatusNotification(context, printer, st)
                return
            }
            startService(
                context,
                Intent(context, PrintForegroundService::class.java)
                    .setAction(ACTION_UPDATE)
                    .putExtra(EX_SESSION, session)
                    .putExtra(EX_PRINTER, printer)
                    .putExtra(EX_STATE, st.state.name)
                    .putExtra(EX_PERCENT, st.progress)
                    .putExtra(EX_LAYER, st.currentLayer)
                    .putExtra(EX_LAYERS, st.totalLayer)
                    .putExtra(EX_REMAIN, st.remainingSec ?: -1)
                    .putExtra(EX_LEVELING, st.isLeveling),
            )
        }

        /** The app is in front again, which lets the service run for another 6 hours after [onTimeout]. */
        fun appReturned(context: Context) {
            if (!fgsTimedOut) return
            fgsTimedOut = false
            // The regular notification goes away by itself too, so a missing one need not have been swiped away.
            shownSession = 0L
            lastStatus?.let { (printer, status) -> notifyStatus(context, printer, status) }
        }

        /** Show a terminal result notification and stop the foreground service. */
        fun finish(context: Context, printer: String, text: String) {
            jobs.stopWatching()
            fgsTimedOut = false
            ensureChannel(context)
            // Stop directly instead of startForegroundService(ACTION_FINISH): works from any
            // lifecycle state, never flashes a dummy progress notification, and any already-queued
            // ACTION_UPDATE carries the invalidated session token and self-terminates.
            stopIfUnused(context)
            postDirectResultNotification(context, context.getString(R.string.sys_printing_on, printer), text)
        }

        /** Stop monitoring quietly (user left the monitor; the print itself continues). */
        fun clear(context: Context) {
            jobs.stopWatching()
            fgsTimedOut = false
            stopIfUnused(context)
        }

        private fun postDirectStatusNotification(context: Context, printer: String, st: PrintStatus) {
            val nm = NotificationManagerCompat.from(context)
            if (!nm.areNotificationsEnabled()) return
            val body = formatBody(st.state.name, st.progress, st.currentLayer, st.totalLayer, st.remainingSec ?: -1, st.isLeveling)
            val content =
                InternalIntentAuth.sign(
                    Intent(context, MainActivity::class.java)
                        .putExtra("open_device_status", true)
                        .addFlags(
                            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                                Intent.FLAG_ACTIVITY_SINGLE_TOP,
                        ),
                )
            val contentIntent =
                PendingIntent.getActivity(
                    context,
                    4301,
                    content,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
            val n = NotificationCompat.Builder(context, PROGRESS_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_launcher_foreground)
                .setContentTitle(context.getString(R.string.sys_printing_on, printer))
                .setContentText(body)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setCategory(NotificationCompat.CATEGORY_PROGRESS)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setContentIntent(contentIntent)
                // Android may stop the app any time now, and nobody would end or update this any more.
                .setTimeoutAfter(WITHOUT_SERVICE_MS)
                .build()
            runCatching { nm.notify(PROGRESS_NOTIFICATION_ID, n) }
        }

        private fun postDirectResultNotification(context: Context, title: String, text: String) {
            context.getSharedPreferences("slicer_prefs", Context.MODE_PRIVATE)
                .edit().putBoolean("pending_device_status", true).apply()
            val nm = NotificationManagerCompat.from(context)
            if (!nm.areNotificationsEnabled()) return
            val content =
                InternalIntentAuth.sign(
                    Intent(context, MainActivity::class.java)
                        .putExtra("open_device_status", true)
                        .addFlags(
                            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                                Intent.FLAG_ACTIVITY_SINGLE_TOP,
                        ),
                )
            val intent =
                PendingIntent.getActivity(
                    context,
                    4302,
                    content,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
            val n = NotificationCompat.Builder(context, RESULT_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_launcher_foreground)
                .setContentTitle(title)
                .setContentText(text)
                .setStyle(NotificationCompat.BigTextStyle().bigText(text))
                .setAutoCancel(true)
                .setContentIntent(intent)
                .build()
            runCatching { nm.notify(RESULT_NOTIFICATION_ID, n) }
        }

        internal fun formatBody(
            state: String?,
            percent: Int,
            layer: Int,
            layers: Int,
            remainingSeconds: Int,
            isLeveling: Boolean = false,
        ): String =
            if (isLeveling && state != PrintJobState.STOPPING.name && state != PrintJobState.PAUSING.name &&
                state != PrintJobState.PAUSED.name && state != PrintJobState.ERROR.name
            ) {
                AppStrings.get(R.string.ui_leveling_bed)
            } else {
                when (state) {
                    null -> AppStrings.get(R.string.cl_status_starting_print)
                    PrintJobState.PAUSED.name ->
                        AppStrings.get(R.string.sys_print_paused_body, percent, fmtRemaining(remainingSeconds))
                    PrintJobState.PRINTING.name ->
                        if (layers > 0) {
                            AppStrings.get(R.string.sys_print_printing_body, percent, layer, layers, fmtRemaining(remainingSeconds))
                        } else {
                            AppStrings.get(R.string.sys_print_printing_body_no_layers, percent, fmtRemaining(remainingSeconds))
                        }
                    PrintJobState.COMPLETED.name -> AppStrings.get(R.string.ui_print_completed)
                    PrintJobState.STOPPED.name -> AppStrings.get(R.string.ui_print_stopped)
                    PrintJobState.ERROR.name -> AppStrings.get(R.string.ui_printer_reported_error)
                    PrintJobState.PAUSING.name -> AppStrings.get(R.string.ui_pausing)
                    PrintJobState.RESUMING.name -> AppStrings.get(R.string.ui_resuming)
                    PrintJobState.STOPPING.name -> AppStrings.get(R.string.ui_stopping)
                    PrintJobState.CONNECTING.name -> AppStrings.get(R.string.ui_connecting_to_printer)
                    PrintJobState.IDLE.name -> AppStrings.get(R.string.sys_printer_idle)
                    else -> AppStrings.get(R.string.sys_monitoring_print)
                }
            }

        private fun fmtRemaining(seconds: Int): String {
            if (seconds <= 0) return AppStrings.get(R.string.sys_calculating)
            val h = seconds / 3600
            val m = (seconds % 3600) / 60
            return if (h > 0) AppStrings.get(R.string.ui_duration_h_m, h, m) else AppStrings.get(R.string.ui_duration_m, m)
        }

        private fun startService(context: Context, intent: Intent) {
            val wasPending = startPending
            try {
                if (intent.action != ACTION_SENDING && !notificationsUsable(context)) {
                    // Notifications blocked: plain started service (the printer monitor
                    // works without the foreground service).
                    context.startService(intent)
                    return
                }
                startPending = true
                ContextCompat.startForegroundService(context, intent)
            } catch (_: Exception) {
                startPending = wasPending
                // Background start restrictions: the monitor works without the service.
            }
        }

        private fun ensureChannel(context: Context) {
            val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            mgr.createNotificationChannel(
                NotificationChannel(PROGRESS_CHANNEL_ID, context.getString(R.string.sys_channel_printing), NotificationManager.IMPORTANCE_LOW),
            )
            mgr.createNotificationChannel(
                NotificationChannel(
                    RESULT_CHANNEL_ID,
                    context.getString(R.string.sys_channel_print_results),
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply { description = context.getString(R.string.sys_channel_print_results_desc) },
            )
        }

        /**
         * True when the FGS progress notification can actually be seen. When the user blocks the
         * app's notifications, callers run the monitor as a plain started service instead: its
         * foreground service only serves the notification.
         */
        private fun notificationsUsable(context: Context): Boolean {
            val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) return false
            // A user-deleted channel reads back null: recreate it (a deleted
            // channel cannot host the FGS notification — "Bad notification" crash).
            if (mgr.getNotificationChannel(PROGRESS_CHANNEL_ID) == null) ensureChannel(context)
            val importance = mgr.getNotificationChannel(PROGRESS_CHANNEL_ID)?.importance
                ?: NotificationManager.IMPORTANCE_LOW
            return importance != NotificationManager.IMPORTANCE_NONE
        }

        private fun isProgressShown(context: Context): Boolean =
            (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
                .activeNotifications
                .any { it.id == PROGRESS_NOTIFICATION_ID }

        /** The print whose notification has been there, so that a missing one was swiped away. */
        private var shownSession = 0L
        private var swipedAway = false

        /** True once the user swiped this print's notification away; it must not come back by itself. */
        private fun isSwipedAway(context: Context): Boolean {
            val shown = isProgressShown(context)
            if (shown) {
                shownSession = jobs.session
            } else if (!notificationsUsable(context)) {
                // Gone because notifications were turned off: back when they are on again.
                shownSession = 0L
            }
            swipedAway = !shown && shownSession == jobs.session
            return swipedAway
        }

        private const val EX_SESSION = "session"
        private const val EX_PRINTER = "printer"
        private const val EX_STATE = "state"
        private const val EX_PERCENT = "percent"
        private const val EX_LAYER = "layer"
        private const val EX_LAYERS = "layers"
        private const val EX_REMAIN = "remain"
        private const val EX_LEVELING = "leveling"
        private const val EX_TEXT = "text"
    }

    private data class PrintNotificationState(
        val state: String,
        val percent: Int,
        val layer: Int,
        val layers: Int,
        val remainingSeconds: Int,
        val isLeveling: Boolean = false,
    )

    private val manager by lazy { NotificationManagerCompat.from(this) }
    private val scope = MainScope()
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        AppStrings.init(this)
        // The app's state came or went: the buttons work differently now, see [actionIntent].
        scope.launch {
            commands.subscriptionCount
                .map { it > 0 }
                .distinctUntilChanged()
                .drop(1)
                .collect { if (startedForeground && isProgressShown(this@PrintForegroundService)) refresh() }
        }
        scope.launch { showSendingSteps() }
    }

    private suspend fun showSendingSteps() {
        var shownId = 0L
        jobs.sending.collect { sending ->
            if (sending == null || !startedForeground) return@collect
            val shown = isProgressShown(this)
            if (shown) shownId = sending.id
            // Gone after it was there: swiped away. Not there yet is fine, that takes a moment.
            if (shown || shownId != sending.id) refresh()
            // Android drops notification updates that come too fast.
            delay(SENDING_UPDATE_MS)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_SENDING -> {
                startPending = false
                val needed = jobs.sending.value != null || (jobs.session != 0L && notificationsUsable(this))
                // Started by startForegroundService(), so it has to go to the foreground even when it is over already.
                if (startedForeground && needed) refresh() else goForeground()
                if (!needed) stopStaleForeground(startId)
            }

            ACTION_START -> {
                startPending = false
                if (isStaleSession(intent)) {
                    stopStaleForeground(startId)
                    return START_NOT_STICKY
                }
                printerName = intent.getStringExtra(EX_PRINTER) ?: printerName
                last = null
                // In the foreground already when this print was just sent; without notifications only for that.
                if (!notificationsUsable(this)) endForeground()
                if (startedForeground) refresh() else beginForeground(startId)
            }

            ACTION_UPDATE -> {
                startPending = false
                if (isStaleSession(intent)) {
                    stopStaleForeground(startId)
                    return START_NOT_STICKY
                }
                printerName = intent.getStringExtra(EX_PRINTER) ?: printerName
                last = PrintNotificationState(
                    state = intent.getStringExtra(EX_STATE) ?: "PRINTING",
                    percent = intent.getIntExtra(EX_PERCENT, -1),
                    layer = intent.getIntExtra(EX_LAYER, 0),
                    layers = intent.getIntExtra(EX_LAYERS, 0),
                    remainingSeconds = intent.getIntExtra(EX_REMAIN, -1),
                    isLeveling = intent.getBooleanExtra(EX_LEVELING, false),
                )
                beginForeground(startId)
                // Not over the next print, which is being sent.
                if (jobs.sending.value == null && !isSwipedAway(this)) refresh()
            }

            ACTION_FINISH -> {
                // startForegroundService() was used to reach us: startForeground() must be
                // called before anything can stopSelf(), or the system kills the process
                // (ForegroundServiceDidNotStartInTimeException).
                beginForeground(startId)
                val printer = intent.getStringExtra(EX_PRINTER) ?: printerName
                val text = intent.getStringExtra(EX_TEXT) ?: getString(R.string.print_finished)
                endForeground()
                notifyResult(getString(R.string.sys_printing_on, printer), text)
                stopSelf()
            }

            ACTION_CLEAR -> {
                endForeground()
                manager.cancel(PROGRESS_NOTIFICATION_ID)
                stopSelf()
            }

            ACTION_PAUSE, ACTION_RESUME, ACTION_STOP -> {
                // Notification action buttons: forward to the ViewModel, which is there without the
                // app's screens too (see [AppStateHolder]). Should it be gone, relaunch MainActivity and
                // hand the action over as an extra (the restored monitor executes it on start).
                val action = intent.action!!
                if (commands.subscriptionCount.value > 0) {
                    commands.tryEmit(action)
                } else {
                    runCatching {
                        startActivity(
                            InternalIntentAuth.sign(
                                Intent(this, MainActivity::class.java)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    .putExtra(EXTRA_PRINT_ACTION, action),
                            ),
                        )
                    }
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun isStaleSession(intent: Intent): Boolean {
        val current = jobs.session
        val incoming = intent.getLongExtra(EX_SESSION, 0L)
        return current == 0L || incoming != current
    }

    /**
     * Satisfy the startForegroundService() contract briefly if this stale intent launched the
     * service fresh, then tear down foreground mode and remove the progress notification at once.
     * Stopping by [startId] leaves the service up when a newer start (the next print) is waiting.
     */
    private fun stopStaleForeground(startId: Int) {
        if (startedForeground && jobs.sending.value != null) return
        if (!startedForeground && notificationsUsable(this)) {
            ServiceCompat.startForeground(
                this,
                PROGRESS_NOTIFICATION_ID,
                build(),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
            )
            startedForeground = true
        }
        endForeground()
        manager.cancel(PROGRESS_NOTIFICATION_ID)
        stopSelf(startId)
    }

    private fun beginForeground(startId: Int) {
        if (!startedForeground && !notificationsUsable(this)) {
            // The service was reached through startForegroundService(): bailing out
            // without startForeground() leaves the promise unresolved and the system
            // kills the process ~10 s later (ForegroundServiceDidNotStartInTimeException).
            // stopSelf() cancels the timeout; the monitor then runs as a plain
            // started service (restarted by the status collector on the next tick
            // once notifications are re-enabled).
            // By startId, so that a print about to be sent keeps the service.
            stopSelf(startId)
            return
        }
        goForeground()
    }

    private fun goForeground() {
        if (startedForeground) return
        ServiceCompat.startForeground(
            this,
            PROGRESS_NOTIFICATION_ID,
            build(),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
        )
        startedForeground = true
        // Starting a print dismisses any pending "Slice completed" result —
        // the print has taken over that model's story.
        manager.cancel(SliceForegroundService.RESULT_NOTIFICATION_ID)
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, WAKELOCK_TAG).apply {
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

    override fun onTimeout(startId: Int, fgsType: Int) {
        // Android 15+ enforces a 6-hour per-24h cap on dataSync foreground services and kills the
        // process with ForegroundServiceDidNotStopInTimeException if the service doesn't stop here.
        // Drop foreground status cleanly; subsequent updates keep refreshing a regular notification.
        fgsTimedOut = true
        endForeground()
        stopSelf()
        // Removed here and not by the user, so the regular one may follow.
        if (!swipedAway) shownSession = 0L
    }

    override fun onDestroy() {
        scope.cancel()
        endForeground()
        super.onDestroy()
    }

    private fun refresh() {
        if (manager.areNotificationsEnabled()) {
            try {
                manager.notify(PROGRESS_NOTIFICATION_ID, build())
            } catch (_: Exception) {
            }
        }
    }

    /**
     * With the app's state gone nobody collects [commands], and since Android 12 a service may not open the
     * app after a tap on its notification. So the buttons then open it themselves, action included.
     */
    private fun actionIntent(action: String): PendingIntent {
        if (commands.subscriptionCount.value > 0) {
            val i = Intent(this, PrintForegroundService::class.java).setAction(action)
            return PendingIntent.getService(this, action.hashCode(), i, PendingIntent.FLAG_IMMUTABLE)
        }
        val i =
            InternalIntentAuth.sign(
                Intent(this, MainActivity::class.java)
                    .putExtra(EXTRA_PRINT_ACTION, action)
                    .addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                            Intent.FLAG_ACTIVITY_SINGLE_TOP,
                    ),
            )
        return PendingIntent.getActivity(
            this,
            action.hashCode(),
            i,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun buildSending(sending: PrintServiceJobs.Sending): Notification =
        NotificationCompat.Builder(this, PROGRESS_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_launcher_foreground)
            .setContentTitle(AppStrings.get(R.string.sys_sending_to, sending.printer))
            .setContentText(sending.text)
            .setProgress(100, sending.percent ?: 0, sending.percent == null)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(openApp(this))
            .build()

    private fun build(): Notification {
        jobs.sending.value?.let { return buildSending(it) }
        val content =
            InternalIntentAuth.sign(
                Intent(this, MainActivity::class.java)
                    .putExtra("open_device_status", true)
                    .addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                            // SINGLE_TOP: after a swipe-kill the task record may survive and a
                            // plain CLEAR_TOP relaunch drops the extras (the tap opened Home).
                            Intent.FLAG_ACTIVITY_SINGLE_TOP,
                    ),
            )
        val contentIntent = PendingIntent.getActivity(
            // Unique request code: SliceForegroundService also builds
            // MainActivity PIs with codes 0/1 — sharing a code silently
            // reuses the slice notification's extras (taps landed on the
            // "Slice finished" screen).
            this, 4301, content, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val st = last
        val body = if (st == null) {
            formatBody(null, -1, 0, 0, -1)
        } else {
            formatBody(st.state, st.percent, st.layer, st.layers, st.remainingSeconds, st.isLeveling)
        }
        val builder = NotificationCompat.Builder(this, PROGRESS_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_launcher_foreground)
            .setContentTitle(getString(R.string.sys_printing_on, printerName))
            .setContentText(body)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(contentIntent)
        if (st == null || st.state.showsControls()) {
            when (st?.state) {
                PrintJobState.PAUSED.name -> builder.addAction(0, getString(R.string.resume), actionIntent(ACTION_RESUME))
                else -> builder.addAction(0, getString(R.string.pause), actionIntent(ACTION_PAUSE))
            }
            builder.addAction(0, getString(R.string.stop), actionIntent(ACTION_STOP))
        }
        return builder.build()
    }

    private fun notifyResult(title: String, text: String) {
        // A swipe-killed task discards the tap's extras, so also record the intent:
        // the next launch consumes it and opens the device status screen.
        getSharedPreferences("slicer_prefs", android.content.Context.MODE_PRIVATE)
            .edit().putBoolean("pending_device_status", true).apply()
        // A finished job has no monitor to show: land on the device status screen
        // (idle state, camera) instead of the plain home screen.
        val content =
            InternalIntentAuth.sign(
                Intent(this, MainActivity::class.java)
                    .putExtra("open_device_status", true)
                    .addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                            // SINGLE_TOP: after a swipe-kill the task record may survive and a
                            // plain CLEAR_TOP relaunch drops the extras (the tap opened Home).
                            Intent.FLAG_ACTIVITY_SINGLE_TOP,
                    ),
            )
        val intent =
            PendingIntent.getActivity(
                this,
                4302,
                content,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        val n = NotificationCompat.Builder(this, RESULT_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_launcher_foreground)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setAutoCancel(true)
            .setContentIntent(intent)
            .build()
        if (manager.areNotificationsEnabled()) {
            try {
                manager.notify(RESULT_NOTIFICATION_ID, n)
            } catch (_: Exception) {
            }
        }
    }

    private fun fmtRemaining(seconds: Int): String {
        if (seconds <= 0) return AppStrings.get(R.string.sys_calculating)
        val h = seconds / 3600
        val m = (seconds % 3600) / 60
        return if (h > 0) AppStrings.get(R.string.ui_duration_h_m, h, m) else AppStrings.get(R.string.ui_duration_m, m)
    }

    private fun String.showsControls(): Boolean =
        this == PrintJobState.PRINTING.name || this == PrintJobState.PAUSED.name ||
            this == PrintJobState.PAUSING.name || this == PrintJobState.RESUMING.name ||
            this == PrintJobState.STOPPING.name || this == PrintJobState.CONNECTING.name
}
