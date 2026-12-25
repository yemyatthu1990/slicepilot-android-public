package world.yemyat.slicepilot

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import world.yemyat.slicepilot.tracking.EventNotifier

/**
 * Keeps the app running while a browser sign-in that ends on our own `localhost` page is open
 * (Bambu Lab / MakerWorld, see [world.yemyat.slicepilot.repo.BambuLoopbackServer]). Without it that page
 * never loads: with battery saver on, Android cuts the network of an app behind the browser within seconds,
 * localhost included, and without it the app is paused after about 40 seconds.
 *
 * A `shortService`: Android 14+ ends it after about 3 minutes ([onTimeout]).
 */
class SignInForegroundService : Service() {
    private val handler = Handler(Looper.getMainLooper())

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startPending = false
        // Started by startForegroundService(), so it has to go to the foreground even when it is over already.
        val shown =
            runCatching {
                ServiceCompat.startForeground(this, NOTIFICATION_ID, notification(), serviceType)
            }.onFailure { Log.w(TAG, "could not go to the foreground", it) }.isSuccess
        if (!shown || waiting == null) {
            end()
        } else {
            handler.removeCallbacksAndMessages(null)
            handler.postDelayed(::end, MAX_WAIT_MS)
        }
        return START_NOT_STICKY
    }

    /** Android's time limit for a short service. Not stopping here would end in an ANR. */
    override fun onTimeout(startId: Int) {
        waiting?.timedOut = true
        end()
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    private fun end() {
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun notification() =
        NotificationCompat
            .Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_launcher_foreground)
            .setContentTitle(getString(R.string.br_finish_in_browser))
            .setOngoing(true)
            .setSilent(true)
            .setContentIntent(
                PendingIntent.getActivity(
                    this,
                    NOTIFICATION_ID,
                    Intent(this, MainActivity::class.java)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                ),
            ).build()

    /** One open browser sign-in. [answered] says whether the localhost page was reached. */
    private class Waiting(
        val source: String,
        val answered: () -> Boolean,
    ) {
        val since = SystemClock.elapsedRealtime()

        @Volatile var timedOut = false
    }

    companion object {
        private const val TAG = "SignInService"
        private const val CHANNEL_ID = "sign_in"
        private const val NOTIFICATION_ID = 4401

        /** Our own limit, for Android versions without one for short services. */
        private const val MAX_WAIT_MS = 10 * 60_000L

        /** How long a waiting answer may take to be read once the app is in front again. */
        private const val ANSWER_GRACE_MS = 5_000L

        private val serviceType =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE
            } else {
                0
            }

        @Volatile private var waiting: Waiting? = null

        /** Android kills the app when a service is stopped before it handled startForegroundService(). */
        @Volatile private var startPending = false

        /** Call right after the browser was opened, while the app still counts as being in front. */
        fun start(
            context: Context,
            source: String,
            answered: () -> Boolean,
        ) {
            waiting = Waiting(source, answered)
            val app = context.applicationContext
            (app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).createNotificationChannel(
                NotificationChannel(CHANNEL_ID, context.getString(R.string.sys_channel_sign_in), NotificationManager.IMPORTANCE_LOW),
            )
            val wasPending = startPending
            startPending = true
            try {
                ContextCompat.startForegroundService(app, Intent(app, SignInForegroundService::class.java))
            } catch (e: Exception) {
                // The sign-in still works without the service when the user is quick.
                startPending = wasPending
                Log.w(TAG, "could not start", e)
            }
        }

        /** The app is in front again: the service is not needed any more, whatever the browser did. */
        fun appReturned(context: Context) {
            val done = waiting ?: return
            waiting = null
            if (!startPending) context.stopService(Intent(context, SignInForegroundService::class.java))
            val secondsAway = (SystemClock.elapsedRealtime() - done.since) / 1000
            Handler(Looper.getMainLooper()).postDelayed({
                if (!done.answered()) {
                    EventNotifier.trackEvent(
                        "browser_sign_in_unanswered",
                        mapOf("source" to done.source, "seconds_away" to secondsAway, "timed_out" to done.timedOut),
                    )
                }
            }, ANSWER_GRACE_MS)
        }
    }
}
