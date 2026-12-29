package nexus.android

import android.app.Activity
import android.app.KeyguardManager
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity

/** Only a system credential confirmation may complete the pending operation. */
class RecoveryAuthActivity : AppCompatActivity() {
    private val prompt = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        complete(if (it.resultCode == Activity.RESULT_OK) "verified" else "cancelled")
    }

    private fun complete(status: String) {
        intent.getStringExtra("request")?.let { MediaBridge.postPickerError(it, status) }
        finish()
    }

    @Suppress("DEPRECATION")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        if (savedInstanceState != null) return
        try {
            val manager = getSystemService(KeyguardManager::class.java)
            val action = if (intent.getBooleanExtra("screenLock", false)) "Подтвердите доступ к Nexus"
            else if (intent.getBooleanExtra("rotate", false))
                "Перевыпустить ключ восстановления" else "Показать ключ восстановления"
            val confirmation = manager?.createConfirmDeviceCredentialIntent("NEXUS", action)
            if (confirmation == null) complete("unavailable") else prompt.launch(confirmation)
        } catch (_: Exception) {
            complete("unavailable")
        }
    }
}
