package nexus.android

import android.Manifest
import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import java.lang.ref.WeakReference

/** No message text, caller names or credentials cross the push boundary. */
object NexusPush {
    private const val CHANNEL = "nexus_activity"
    private const val PREFS = "nexus_push"
    private var screen = WeakReference<Activity>(null)
    @Volatile private var current = ""
    @Volatile private var fetching = false
    @Volatile private var generation = 0

    fun attach(activity: Activity) { screen = WeakReference(activity) }
    private fun prefs(c: Context) = c.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private fun allowed(c: Context) = Build.VERSION.SDK_INT < 33 ||
        c.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
    private fun configured(c: Context) = FirebaseApp.getApps(c).isNotEmpty()

    fun settings(): Boolean {
        val a = screen.get() ?: return false
        if (!configured(a)) return false
        a.runOnUiThread {
            if (Build.VERSION.SDK_INT >= 33 && !allowed(a) && !prefs(a).getBoolean("asked", false)) {
                prefs(a).edit().putBoolean("asked", true).apply()
                a.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 7481)
            } else {
                a.startActivity(Intent(android.provider.Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(android.provider.Settings.EXTRA_APP_PACKAGE, a.packageName))
            }
        }
        return true
    }

    fun token(c: Context): String {
        if (!configured(c)) return "unconfigured"
        val nm = c.getSystemService(NotificationManager::class.java)
        if (!allowed(c) || !nm.areNotificationsEnabled()) return "disabled"
        nm.createNotificationChannel(NotificationChannel(CHANNEL, "Сообщения и звонки", NotificationManager.IMPORTANCE_HIGH))
        if (nm.getNotificationChannel(CHANNEL)?.importance == NotificationManager.IMPORTANCE_NONE) return "disabled"
        if (current.isEmpty() && !fetching) {
            fetching = true
            val epoch = generation
            FirebaseMessaging.getInstance().token.addOnCompleteListener {
                if (epoch == generation) {
                    if (it.isSuccessful) current = it.result.orEmpty()
                    fetching = false
                }
            }
        }
        return current
    }

    fun renewed(token: String) { current = token }

    fun setRegistered(c: Context, enabled: Boolean) {
        prefs(c).edit().putBoolean("registered", enabled).apply()
        if (!enabled) {
            generation++
            current = ""
            fetching = false
            c.getSystemService(NotificationManager::class.java).cancel("nexus", 1)
        }
    }

    fun notify(c: Context, kind: String?) {
        if (!allowed(c) || !prefs(c).getBoolean("registered", false)) return
        val body = when (kind) {
            "message" -> "Новое сообщение"
            "call" -> "Входящий звонок"
            "missed_call" -> "Пропущенный звонок"
            else -> return
        }
        val open = PendingIntent.getActivity(c, 841, Intent(c, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val note = Notification.Builder(c, CHANNEL)
            .setSmallIcon(android.R.drawable.stat_notify_chat)
            .setContentTitle("NEXUS").setContentText(body).setContentIntent(open)
            .setVisibility(Notification.VISIBILITY_PRIVATE).setAutoCancel(true)
            .setTimeoutAfter(if (kind == "call") 45_000L else 86_400_000L).build()
        c.getSystemService(NotificationManager::class.java).notify("nexus", 1, note)
    }
}

class NexusMessaging : FirebaseMessagingService() {
    override fun onNewToken(token: String) = NexusPush.renewed(token)
    override fun onMessageReceived(message: RemoteMessage) = NexusPush.notify(this, message.data["kind"])
}
