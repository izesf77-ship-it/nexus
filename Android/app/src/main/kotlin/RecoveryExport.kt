package nexus.android

import android.app.Activity
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity

/** Only the document name goes through the chooser. Never persist the pending
 * bytes or put them in a URI, Intent, saved state, app cache or diagnostics. */
internal class RecoveryExport(private val activity: AppCompatActivity) {
    private val handler = Handler(Looper.getMainLooper())
    private var bytes: ByteArray? = null
    private var deadline = 0L
    private var waiting = false
    private val expire = Runnable { clear() }

    fun clear() {
        handler.removeCallbacks(expire)
        bytes?.fill(0)
        bytes = null
    }

    private fun notifyUser(message: String) {
        Toast.makeText(activity.applicationContext, message, Toast.LENGTH_LONG).show()
    }

    private val picker = activity.registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        waiting = false
        val uri = result.data?.data
        val document = bytes
        if (result.resultCode != Activity.RESULT_OK) {
            clear()
        } else if (document == null || SystemClock.elapsedRealtime() >= deadline || uri == null ||
            uri.scheme != "content" || uri.authority.isNullOrEmpty()) {
            clear()
            notifyUser("Сохранение отменено. Откройте ключ и повторите попытку.")
        } else {
            bytes = null
            handler.removeCallbacks(expire)
            val context = activity.applicationContext
            Thread {
                val success = try {
                    val stream = context.contentResolver.openOutputStream(uri, "wt")
                    stream?.use { it.write(document) } != null
                } catch (_: Exception) {
                    false
                } finally {
                    document.fill(0)
                }
                handler.post {
                    notifyUser(if (success) "Ключ сохранён в файл" else "Не удалось записать файл ключа")
                }
            }.start()
        }
    }

    fun start(text: String) {
        if (waiting || activity.isFinishing || activity.isDestroyed ||
            !activity.lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.RESUMED)) {
            notifyUser("Не удалось открыть выбор файла")
            return
        }
        waiting = true
        bytes = text.toByteArray(Charsets.UTF_8)
        deadline = SystemClock.elapsedRealtime() + 120_000L
        handler.postDelayed(expire, 120_000L)
        try {
            picker.launch(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "text/plain"
                putExtra(Intent.EXTRA_TITLE, "NEXUS_Recovery_Key.txt")
                putExtra(Intent.EXTRA_LOCAL_ONLY, true)
            })
        } catch (_: Exception) {
            waiting = false
            clear()
            notifyUser("Не удалось открыть выбор файла")
        }
    }
}
