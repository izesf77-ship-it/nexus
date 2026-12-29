package nexus.android

import android.Manifest
import android.app.*
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build

/** Inexact, device-local reminders. The OS receives only a random UUID and a
 * deadline. The text is displayed after unlocking the signed-in Nexus client. */
class LocalReminder : BroadcastReceiver() {
    companion object {
        private const val CHANNEL = "nexus_reminders"
        private val format = Regex("[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}")
        fun update(c: Context, id: String, ms: Long): Boolean {
            if (!format.matches(id)) return false
            return try {
                val alarms = c.getSystemService(AlarmManager::class.java) ?: return false
                val intent = Intent(c, LocalReminder::class.java).setData(Uri.parse("nexus-local://reminder/$id"))
                val flags = PendingIntent.FLAG_IMMUTABLE or
                    (if (ms > 0) PendingIntent.FLAG_UPDATE_CURRENT else PendingIntent.FLAG_NO_CREATE)
                val token = PendingIntent.getBroadcast(c, 0, intent, flags)
                if (ms <= 0) {
                    if (token != null) { alarms.cancel(token); token.cancel() }
                    c.getSystemService(NotificationManager::class.java)?.cancel(id, 1)
                } else if (ms > System.currentTimeMillis() && token != null) {
                    alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, ms, token)
                }
                true
            } catch (_: Exception) { false }
        }
    }

    override fun onReceive(c: Context, intent: Intent) {
        val id = intent.data?.lastPathSegment ?: return
        if (!format.matches(id)) return
        if (Build.VERSION.SDK_INT >= 33 && c.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
        try {
            val nm = c.getSystemService(NotificationManager::class.java) ?: return
            nm.createNotificationChannel(NotificationChannel(CHANNEL, "Напоминания", NotificationManager.IMPORTANCE_DEFAULT))
            val open = PendingIntent.getActivity(c, 903, Intent(c, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE)
            nm.notify(id, 1, Notification.Builder(c, CHANNEL)
                .setContentTitle("Nexus").setContentText("У вас есть напоминание")
                .setSmallIcon(android.R.drawable.stat_notify_chat).setContentIntent(open)
                .setVisibility(Notification.VISIBILITY_PRIVATE).setAutoCancel(true).build())
        } catch (_: Exception) { /* in-app due list still works */ }
    }
}
