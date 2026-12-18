package nexus.android

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import java.io.File
import java.io.FileOutputStream

/**
 * Системный выбор одного файла любого типа.
 *
 * `OpenDocument` вместо `GetContent`: он отдаёт стабильный URI и умеет
 * открывать «Недавние», «Загрузки» и облачные провайдеры, а не только
 * локальную память. Право на файл живёт до перезапуска, поэтому содержимое
 * сразу копируется в кэш приложения — дальше с ним работает Swift.
 *
 * Имя и MIME берутся у провайдера: по ним строится пузырь в переписке
 * (иконка, расширение, размер), поэтому «file.bin» вместо «договор.pdf»
 * выглядел бы как ошибка.
 */
class DocumentPickActivity : AppCompatActivity() {
    private val picker = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri == null) {
            finish()
            return@registerForActivityResult
        }
        val meta = describe(uri)
        val path = copyToCache(uri, meta.suffix)
        if (path != null) {
            MediaBridge.postDocument(path, meta.name, meta.mime)
        } else {
            MediaBridge.postPickerError("documentError", "Не удалось прочитать файл")
        }
        finish()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) {
            picker.launch(arrayOf("*/*"))
        }
    }

    private data class Meta(val name: String, val suffix: String, val mime: String)

    private fun describe(uri: Uri): Meta {
        var name = "Файл"
        var size = 0L
        try {
            contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    val sizeIndex = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (nameIndex >= 0) cursor.getString(nameIndex)?.let { name = it }
                    if (sizeIndex >= 0 && !cursor.isNull(sizeIndex)) size = cursor.getLong(sizeIndex)
                }
            }
        } catch (e: Exception) {
            // Провайдер вправе не отвечать на запрос метаданных — имя тогда
            // соберём из последнего сегмента пути.
            uri.lastPathSegment?.let { name = it }
        }
        val suffix = name.substringAfterLast('.', "").lowercase().filter { it.isLetterOrDigit() }.take(8)
        val mime = contentResolver.getType(uri) ?: "application/octet-stream"
        return Meta(name.ifBlank { "Файл" }, suffix, mime)
    }

    private fun copyToCache(uri: Uri, suffix: String): String? = try {
        val tail = if (suffix.isEmpty()) "bin" else suffix
        val file = File(cacheDir, "doc-${System.currentTimeMillis()}.$tail")
        contentResolver.openInputStream(uri)?.use { input ->
            FileOutputStream(file).use { output -> input.copyTo(output) }
        } ?: return null
        file.absolutePath
    } catch (e: Exception) {
        null
    }
}
