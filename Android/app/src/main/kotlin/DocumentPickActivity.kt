package nexus.android

import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import android.widget.ProgressBar
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import java.io.File
import org.json.JSONArray
import org.json.JSONObject

/** The system grants access only to the selection. Never pass a provider URL
 * or use a provider-supplied filename as a path in private storage. */
class DocumentPickActivity : AppCompatActivity() {
    private val request get() = intent.getStringExtra("request").orEmpty()
    private val photos = registerForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(10)) {
        copySelection(it, visual = true)
    }
    private val documents = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) {
        copySelection(it, visual = false)
    }
    private val theme = registerForActivityResult(ActivityResultContracts.OpenDocument()) {
        copySelection(listOfNotNull(it), visual = false)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState != null) return
        try {
            when (intent.getStringExtra("source")) {
                "gallery" -> photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo))
                "theme" -> theme.launch(arrayOf("*/*"))
                else -> documents.launch(arrayOf("*/*"))
            }
        } catch (_: Exception) {
            MediaBridge.postPickerError(request, "Не удалось открыть выбор файлов")
            finish()
        }
    }

    private fun copySelection(uris: List<Uri>, visual: Boolean) {
        if (uris.isEmpty() || (visual && uris.size > 10)) {
            if (uris.isEmpty()) MediaBridge.postSelection(request, JSONArray())
            else MediaBridge.postPickerError(request, "Можно выбрать не больше 10 фото и видео")
            finish()
            return
        }
        setContentView(ProgressBar(this))
        Thread {
            val copies = mutableListOf<File>()
            val files = JSONArray()
            var failure = "Не удалось прочитать файл"
            try {
                for (uri in uris) {
                    check(!isFinishing && !isDestroyed)
                    val name = runCatching {
                        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                            ?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0) else null }
                    }.getOrNull().orEmpty().substringAfterLast('/').substringAfterLast('\\')
                        .filterNot { it.isISOControl() }.trim().ifBlank { "Файл" }
                    failure = "Не удалось открыть «$name»"
                    val mime = contentResolver.getType(uri)
                        ?: MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
                        ?: "application/octet-stream"
                    val kind = when {
                        !visual -> "document"
                        mime.startsWith("video/") -> "video"
                        mime.startsWith("image/") -> "photo"
                        else -> error("Not visual media")
                    }
                    val copy = File.createTempFile("attachment-", ".bin", cacheDir)
                    copies.add(copy)
                    checkNotNull(contentResolver.openInputStream(uri)).use { input ->
                        copy.outputStream().use { output ->
                            val buffer = ByteArray(65536)
                            var bytes = 0L
                            while (true) {
                                check(!isFinishing && !isDestroyed)
                                val count = input.read(buffer)
                                if (count < 0) break
                                bytes += count
                                if (bytes > MAX_CLEAR_BYTES) {
                                    failure = "Файл «$name» слишком большой. Лимит с учётом шифрования — 2 ГБ."
                                    error("Too large")
                                }
                                output.write(buffer, 0, count)
                            }
                            if (bytes == 0L) {
                                failure = "Файл «$name» пуст."
                                error("Empty")
                            }
                        }
                    }
                    files.put(attachment(copy, kind, name, mime))
                }
                check(!isFinishing && !isDestroyed)
                MediaBridge.postSelection(request, files)
            } catch (_: Exception) {
                copies.forEach { it.delete() }
                if (isFinishing || isDestroyed) MediaBridge.postSelection(request, JSONArray())
                else MediaBridge.postPickerError(request, failure)
            } finally {
                runOnUiThread { finish() }
            }
        }.start()
    }

    companion object {
        const val MAX_CLEAR_BYTES = 2147483648L - 13 - 32 * 2048
        fun attachment(file: File, kind: String, name: String, mime: String): JSONObject =
            JSONObject().put("path", file.absolutePath).put("kind", kind).put("name", name).put("mime", mime)
    }
}
