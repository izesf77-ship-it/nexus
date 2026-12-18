package nexus.android

import android.Manifest
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Bundle
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import java.io.File

/**
 * Съёмка фото системной камерой.
 *
 * Своя Activity, потому что `ACTION_IMAGE_CAPTURE` — это отдельное
 * приложение, а не экран внутри SwiftUI. Снимок пишется сразу в файл: так
 * не приходится тащить через границу мегабайты Bitmap, а EXIF и ориентация
 * остаются в файле, как их записала камера.
 *
 * Разрешение CAMERA спрашивается здесь же. Приложение объявляет его ради
 * кружков, а Android в этом случае требует выданное разрешение и для
 * системной камеры — иначе `TakePicture` молча возвращает false.
 */
class CameraCaptureActivity : AppCompatActivity() {
    private var target: File? = null

    private val capture = registerForActivityResult(ActivityResultContracts.TakePicture()) { ok: Boolean ->
        val file = target
        if (ok && file != null && file.length() > 0) {
            MediaBridge.postPhoto(file.absolutePath)
        } else if (!ok) {
            MediaBridge.postPickerError("photoError", "Съёмка отменена")
        }
        finish()
    }

    private val permission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted: Boolean ->
        if (granted) {
            launchCamera()
        } else {
            MediaBridge.postPickerError("photoError", "Нет разрешения на камеру")
            finish()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState != null) {
            // Активность пересоздали во время съёмки: результат уже потерян,
            // честнее закрыться, чем показать пустой экран.
            finish()
            return
        }
        val granted = ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED
        if (granted) launchCamera() else permission.launch(Manifest.permission.CAMERA)
    }

    private fun launchCamera() {
        val directory = File(cacheDir, "camera").apply { mkdirs() }
        val file = File(directory, "shot-${System.currentTimeMillis()}.jpg")
        target = file
        val uri: Uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        try {
            capture.launch(uri)
        } catch (e: Exception) {
            MediaBridge.postPickerError("photoError", "Камера недоступна: ${e.message}")
            finish()
        }
    }
}
