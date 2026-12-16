package com.jarvis.jarvis_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.provider.Settings

/**
 * Keeps the mic usable while Jarvis is in the background so the "Hey Jarvis"
 * wake word keeps working. The detection itself runs in Dart; this service
 * only holds the foreground-service (microphone) status Android 14 requires,
 * with its permanent notification.
 */
class WakeService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannels(this)
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val n = Notification.Builder(this, CH_LISTEN)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Jarvis is listening for \"Hey Jarvis\"")
            .setContentText("Turn off in Admin → Voice — listening")
            .setContentIntent(open)
            .setOngoing(true)
            .build()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(ID_LISTEN, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(ID_LISTEN, n)
            }
        } catch (t: Throwable) {
            // e.g. started while not in the foreground: wake word then only
            // works while Jarvis is open.
            android.util.Log.w("Jarvis", "WakeService could not start", t)
            stopSelf()
        }
        return START_STICKY
    }

    companion object {
        private const val CH_LISTEN = "wake_listen"
        private const val CH_WAKE = "wake_alert"
        private const val ID_LISTEN = 41
        private const val ID_WAKE = 42

        fun ensureChannels(c: Context) {
            val nm = c.getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(
                NotificationChannel(CH_LISTEN, "Wake word", NotificationManager.IMPORTANCE_LOW)
                    .apply { setShowBadge(false) }
            )
            nm.createNotificationChannel(
                NotificationChannel(CH_WAKE, "Hey Jarvis alerts", NotificationManager.IMPORTANCE_HIGH)
            )
        }

        fun assistIntent(c: Context) = Intent(Intent.ACTION_ASSIST)
            .setClass(c, MainActivity::class.java)
            .addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
            )

        /**
         * Wake word heard in the background: open Jarvis as the assistant.
         * Android only allows that with "Display over other apps"; otherwise
         * post a heads-up "tap to talk" notification.
         */
        fun wake(c: Context) {
            if (Settings.canDrawOverlays(c)) {
                try {
                    c.startActivity(assistIntent(c))
                    return
                } catch (t: Throwable) {
                    android.util.Log.w("Jarvis", "Could not open from background", t)
                }
            }
            ensureChannels(c)
            val pi = PendingIntent.getActivity(
                c, 1, assistIntent(c),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val n = Notification.Builder(c, CH_WAKE)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle("Hey Jarvis")
                .setContentText("Tap to talk")
                .setContentIntent(pi)
                .setAutoCancel(true)
                .setTimeoutAfter(15000)
                .setCategory(Notification.CATEGORY_CALL)
                .build()
            c.getSystemService(NotificationManager::class.java).notify(ID_WAKE, n)
        }
    }
}
