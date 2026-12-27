package nexus.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.os.SystemClock
import java.util.UUID

/** Expiry is best effort. Android may refuse clipboard access until foreground. */
internal object RecoveryClipboard {
    private const val TTL = 60_000L
    private var label: String? = null
    private var deadline = 0L

    @Synchronized fun copy(context: Context, text: String): Boolean {
        val app = context.applicationContext
        val clipboard = app.getSystemService(ClipboardManager::class.java) ?: return false
        val tag = "Nexus-" + UUID.randomUUID()
        val clip = ClipData.newPlainText(tag, text)
        clip.description.extras = PersistableBundle().apply {
            putBoolean("android.content.extra.IS_SENSITIVE", true)
        }
        return try {
            clipboard.setPrimaryClip(clip)
            label = tag
            deadline = SystemClock.elapsedRealtime() + TTL
            // The timer retains neither the activity nor the copied text.
            Handler(Looper.getMainLooper()).postDelayed({ clearIfExpired(app) }, TTL)
            true
        } catch (_: SecurityException) { false }
    }

    @Synchronized fun clearIfExpired(context: Context) {
        val tag = label ?: return
        if (SystemClock.elapsedRealtime() < deadline) return
        val clipboard = context.getSystemService(ClipboardManager::class.java) ?: return
        try {
            val current = clipboard.primaryClipDescription ?: return
            if (current.label?.toString() == tag) clipboard.clearPrimaryClip()
            label = null
        } catch (_: SecurityException) {
            // Retry on focus. Never replace a newer copy from another app.
        }
    }
}
