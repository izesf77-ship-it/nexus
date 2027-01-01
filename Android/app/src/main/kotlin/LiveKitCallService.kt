package nexus.android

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
import android.util.Log

/**
 * Foreground-сервис звонка: держит процесс живым, пока идёт разговор, и
 * показывает уведомление с типом `microphone`/`camera`.
 *
 * Медиа-сессией владеет [LiveKitCallActivity] (Room + SurfaceViewRenderer):
 * сервис без UI не может рендерить видео, а держать Room в двух местах — это
 * два источника истины. Здесь только жизненный цикл процесса и уведомление.
 *
 * На Android 14+ без объявленных `foregroundServiceType` и разрешений
 * FOREGROUND_SERVICE_MICROPHONE/CAMERA старт сервиса упадёт — они добавлены в
 * AndroidManifest.xml вместе с RECORD_AUDIO/CAMERA, а runtime-разрешения
 * спрашивает Activity до подключения.
 */
class LiveKitCallService : Service() {

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val video = intent?.getBooleanExtra(EXTRA_VIDEO, false) ?: false
        try {
            ensureChannel()
            val notification = buildNotification()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val type = if (video) {
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
                } else {
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                }
                startForeground(NOTIFICATION_ID, notification, type)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Call notification unavailable: ${e.javaClass.simpleName}")
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Звонки",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Активный звонок NEXUS"
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
        val contentIntent = launchIntent?.let {
            PendingIntent.getActivity(
                this,
                0,
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        builder
            .setSmallIcon(android.R.drawable.ic_menu_call)
            .setContentTitle("NEXUS")
            .setContentText("Идёт звонок")
            .setOngoing(true)
        if (contentIntent != null) builder.setContentIntent(contentIntent)
        return builder.build()
    }

    companion object {
        private const val TAG = "NexusLiveKitService"
        private const val CHANNEL_ID = "nexus.calls"
        private const val NOTIFICATION_ID = 4210
        private const val EXTRA_VIDEO = "nexus.livekit.service.video"

        fun start(context: Context, video: Boolean) {
            val intent = Intent(context, LiveKitCallService::class.java)
                .putExtra(EXTRA_VIDEO, video)
            try {
                // Only called by a resumed Activity. A normal service can
                // promote itself immediately, but has no mandatory foreground
                // timeout if the OS revokes a permission or the caller hangs up.
                context.startService(intent)
            } catch (e: Exception) {
                Log.w(TAG, "Call service start failed: ${e.message}")
            }
        }

        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, LiveKitCallService::class.java))
            } catch (e: Exception) {
                Log.w(TAG, "stopService failed: ${e.message}")
            }
        }
    }
}
