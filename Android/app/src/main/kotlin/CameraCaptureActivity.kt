package nexus.android

import android.Manifest
import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.provider.MediaStore
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import java.io.File
import org.json.JSONArray

/** Normal camera attachments. Round video notes use VideoNoteRecordActivity. */
class CameraCaptureActivity : AppCompatActivity() {
    private val request get() = intent.getStringExtra("request").orEmpty()
    private var target: File? = null
    private var video = false
    private var waiting = false

    private val capture = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        val file = target
        when {
            it.resultCode != RESULT_OK -> cancel()
            file == null || file.length() == 0L -> fail("Не удалось сохранить запись")
            file.length() > DocumentPickActivity.MAX_CLEAR_BYTES -> fail("Файл слишком большой")
            else -> {
                val item = if (video) DocumentPickActivity.attachment(file, "video", "Видео.mp4", "video/mp4")
                           else DocumentPickActivity.attachment(file, "photo", "Фото.jpg", "image/jpeg")
                MediaBridge.postSelection(request, JSONArray().put(item))
                finish()
            }
        }
    }

    private val permission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) launchCamera() else fail("Нет разрешения на камеру")
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState?.getBoolean("waiting") == true) {
            waiting = true
            video = savedInstanceState.getBoolean("video")
            target = savedInstanceState.getString("path")?.let { File(it) }
            return
        }
        AlertDialog.Builder(this).setTitle("Камера").setItems(arrayOf("Фото", "Видео")) { _, choice ->
            video = choice == 1
            waiting = true
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                launchCamera()
            } else permission.launch(Manifest.permission.CAMERA)
        }.setNegativeButton("Отмена") { _, _ -> cancel() }.setOnCancelListener { cancel() }.show()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putBoolean("waiting", waiting)
        outState.putBoolean("video", video)
        outState.putString("path", target?.absolutePath)
        super.onSaveInstanceState(outState)
    }

    private fun launchCamera() {
        try {
            val dir = File(cacheDir, "camera").apply { mkdirs() }
            val file = File.createTempFile("shot-", if (video) ".mp4" else ".jpg", dir)
            target = file
            val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
            capture.launch(Intent(if (video) MediaStore.ACTION_VIDEO_CAPTURE else MediaStore.ACTION_IMAGE_CAPTURE).apply {
                putExtra(MediaStore.EXTRA_OUTPUT, uri)
                clipData = ClipData.newRawUri("capture", uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                if (video) putExtra(MediaStore.EXTRA_DURATION_LIMIT, 60)
            })
        } catch (_: Exception) { fail("Камера недоступна") }
    }

    private fun cancel() {
        target?.delete()
        MediaBridge.postSelection(request, JSONArray())
        finish()
    }

    private fun fail(message: String) {
        target?.delete()
        MediaBridge.postPickerError(request, message)
        finish()
    }
}
