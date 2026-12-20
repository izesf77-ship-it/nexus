package nexus.android

import android.content.ClipData
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.FileProvider
import java.io.File

/** Only called after an explicit save or share gesture, on a background thread. */
internal object MediaExport {
    fun photo(ctx: Context, source: File, save: Boolean): String {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(source.path, bounds)
        val mime = bounds.outMimeType ?: return "failed"
        if (!mime.startsWith("image/") || bounds.outWidth <= 0 || bounds.outHeight <= 0) return "failed"
        return export(ctx, source, save, mime, video = false)
    }

    fun video(ctx: Context, source: File, save: Boolean): String {
        val reader = MediaMetadataRetriever()
        val mime = try {
            reader.setDataSource(source.path)
            if (reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO) != "yes") return "failed"
            reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_MIMETYPE) ?: return "failed"
        } finally {
            reader.release()
        }
        if (!mime.startsWith("video/")) return "failed"
        return export(ctx, source, save, mime, video = true)
    }

    private fun export(ctx: Context, source: File, save: Boolean, mime: String, video: Boolean): String {
        val suffix = MimeTypeMap.getSingleton().getExtensionFromMimeType(mime) ?: if (video) "mp4" else "jpg"
        val name = "NEXUS-${System.currentTimeMillis()}.$suffix"
        if (save && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = ctx.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, name)
                put(MediaStore.Images.Media.MIME_TYPE, mime)
                put(MediaStore.Images.Media.RELATIVE_PATH, if (video) "Movies/NEXUS" else "Pictures/NEXUS")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val collection = if (video) MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            val uri = resolver.insert(collection, values) ?: return "failed"
            try {
                checkNotNull(resolver.openOutputStream(uri)).use { output ->
                    source.inputStream().use { input -> input.copyTo(output) }
                }
                values.clear()
                values.put(MediaStore.Images.Media.IS_PENDING, 0)
                check(resolver.update(uri, values, null, null) > 0)
                return "saved"
            } catch (e: Exception) {
                resolver.delete(uri, null, null)
                throw e
            }
        }

        return stage(ctx, source, suffix) { copy ->
            if (save) {
                Intent(ctx, SaveMediaActivity::class.java).putExtra("file", copy.absolutePath)
                    .putExtra("name", name).putExtra("mime", mime)
            } else {
                val uri = FileProvider.getUriForFile(ctx, "${ctx.packageName}.fileprovider", copy, name)
                val share = Intent(Intent.ACTION_SEND).apply {
                    type = mime
                    putExtra(Intent.EXTRA_STREAM, uri)
                    clipData = ClipData.newRawUri("media", uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                Intent.createChooser(share, "Поделиться")
            }
        }
    }

    fun openDocument(ctx: Context, source: File, mime: String, displayName: String): Boolean {
        val name = displayName.substringAfterLast('/').substringAfterLast('\\')
            .filterNot { it.isISOControl() || it in '\u202a'..'\u202e' || it in '\u2066'..'\u2069' }
            .trim().trim('.').takeLast(120).ifBlank { "document" }
        val suffix = name.substringAfterLast('.', "").lowercase()
            .takeIf { it.matches(Regex("[a-z0-9]{1,12}")) } ?: "bin"
        val type = mime.substringBefore(';').trim().takeUnless { it.isBlank() || it == "application/octet-stream" }
            ?: MimeTypeMap.getSingleton().getMimeTypeFromExtension(suffix) ?: "*/*"
        return stage(ctx, source, suffix) { copy ->
            val uri = FileProvider.getUriForFile(ctx, "${ctx.packageName}.fileprovider", copy, name)
            Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, type)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
        } == "started"
    }

    // Only the random copy is addressable by FileProvider. Never expose the outbox or a caller's path.
    private fun stage(ctx: Context, source: File, suffix: String, intent: (File) -> Intent): String {
        val folder = File(ctx.cacheDir, "media-cache/exports").apply { mkdirs() }
        val cutoff = System.currentTimeMillis() - 86400000L
        folder.listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.delete() }
        val copy = File.createTempFile("export-", ".$suffix", folder)
        try {
            source.inputStream().use { input -> copy.outputStream().use { output -> input.copyTo(output) } }
            ctx.startActivity(intent(copy).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            return "started"
        } catch (e: Exception) {
            copy.delete()
            throw e
        }
    }
}

/** Android 9 uses the system destination picker without broad storage permission. */
class SaveMediaActivity : AppCompatActivity() {
    private val source get() = File(checkNotNull(intent.getStringExtra("file")))
    private val save = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val uri = result.data?.data
        if (result.resultCode != RESULT_OK || uri == null) {
            source.delete()
            finish()
            return@registerForActivityResult
        }
        Thread {
            val ok = runCatching {
                checkNotNull(contentResolver.openOutputStream(uri)).use { output ->
                    source.inputStream().use { input -> input.copyTo(output) }
                }
            }.isSuccess
            source.delete()
            runOnUiThread {
                Toast.makeText(this, if (ok) "Файл сохранён" else "Не удалось сохранить файл", Toast.LENGTH_SHORT).show()
                finish()
            }
        }.start()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState != null) return
        val picker = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = this@SaveMediaActivity.intent.getStringExtra("mime")
            putExtra(Intent.EXTRA_TITLE, this@SaveMediaActivity.intent.getStringExtra("name"))
        }
        try {
            save.launch(picker)
        } catch (_: Exception) {
            source.delete()
            Toast.makeText(this, "Не удалось выбрать место для сохранения", Toast.LENGTH_SHORT).show()
            finish()
        }
    }
}
