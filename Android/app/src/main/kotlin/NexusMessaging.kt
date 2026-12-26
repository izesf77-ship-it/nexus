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

    @Synchronized fun setRegistered(c: Context, enabled: Boolean) {
        prefs(c).edit().putBoolean("registered", enabled).apply()
        if (!enabled) {
            generation++
            current = ""
            fetching = false
            val manager = c.getSystemService(NotificationManager::class.java)
            manager.activeNotifications.filter { it.tag?.startsWith("nexus:") == true || it.tag == "nexus" }
                .forEach { manager.cancel(it.tag, it.id) }
            c.getSharedPreferences("push_routes", Context.MODE_PRIVATE).edit().clear().apply()
        }
    }

    // MainActivity is exported. Only accept one-shot routes minted by this
    // installation, including after process death. Never trust raw Intent IDs.
    @Synchronized fun consume(c: Context, intent: Intent): String? {
        val key = intent.action?.takeIf { it.startsWith("nexus.push.") } ?: return null
        val routes = c.getSharedPreferences("push_routes", Context.MODE_PRIVATE)
        val route = routes.getString(key, null) ?: return null
        routes.edit().remove(key).apply()
        if (!prefs(c).getBoolean("registered", false)) return null
        if ((route.substringBefore('|').toLongOrNull() ?: 0L) < System.currentTimeMillis()) return null
        return route.substringAfter('|')
    }

    @Synchronized fun notify(c: Context, data: Map<String, String>) {
        val kind = data["kind"]
        if (!allowed(c) || !prefs(c).getBoolean("registered", false)) return
        val body = when (kind) {
            "message" -> "Новое сообщение"
            "call" -> "Входящий звонок"
            "missed_call" -> "Пропущенный звонок"
            else -> return
        }
        val chat = data["chat_id"].orEmpty()
        val message = data["message_id"].orEmpty()
        val tag = "nexus:" + (if (kind == "message") "msg:" else "call:") + chat
        val timeout = if (kind == "call") 45_000L else 86_400_000L
        val key = java.util.UUID.randomUUID()
        val routes = c.getSharedPreferences("push_routes", Context.MODE_PRIVATE)
        val edit = routes.edit()
        val now = System.currentTimeMillis()
        for ((oldKey, value) in routes.all) {
            val entry = value.toString()
            if ((entry.substringBefore('|').toLongOrNull() ?: 0L) < now ||
                entry.substringAfter('|').substringBefore('\n') == chat && oldKey.startsWith("nexus.push.$kind.")) {
                edit.remove(oldKey)
            }
        }
        val action = "nexus.push.$kind.$key"
        edit.putString(action, "${now + timeout}|$chat\n$message").apply()
        val open = PendingIntent.getActivity(c, 841, Intent(c, MainActivity::class.java).setAction(action)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val note = Notification.Builder(c, CHANNEL)
            .setSmallIcon(android.R.drawable.stat_notify_chat)
            .setContentTitle("NEXUS").setContentText(body).setContentIntent(open)
            .setVisibility(Notification.VISIBILITY_PRIVATE).setAutoCancel(true)
            // Avoid Android's automatic cross-chat summary: its launcher
            // intent cannot identify the message the user tapped.
            .setGroup(tag)
            .setTimeoutAfter(timeout).build()
        c.getSystemService(NotificationManager::class.java).notify(tag, 1, note)
    }
}

class NexusMessaging : FirebaseMessagingService() {
    override fun onNewToken(token: String) = NexusPush.renewed(token)
    override fun onMessageReceived(message: RemoteMessage) = NexusPush.notify(this, message.data)
}
