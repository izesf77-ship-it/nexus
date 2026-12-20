package nexus.android

import android.content.ClipData
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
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
internal object PhotoExport {
    fun export(ctx: Context, source: File, save: Boolean): String {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(source.path, bounds)
        val mime = bounds.outMimeType ?: return "failed"
        if (!mime.startsWith("image/") || bounds.outWidth <= 0 || bounds.outHeight <= 0) return "failed"
        val suffix = MimeTypeMap.getSingleton().getExtensionFromMimeType(mime) ?: "jpg"
        val name = "NEXUS-${System.currentTimeMillis()}.$suffix"
        if (save && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = ctx.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, name)
                put(MediaStore.Images.Media.MIME_TYPE, mime)
                put(MediaStore.Images.Media.RELATIVE_PATH, "Pictures/NEXUS")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values) ?: return "failed"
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

        // Do not grant a recipient access to the encrypted chat outbox.
        val folder = File(ctx.cacheDir, "media-cache/exports").apply { mkdirs() }
        folder.listFiles()?.filter { it.lastModified() < System.currentTimeMillis() - 86400000L }?.forEach { it.delete() }
        val copy = File.createTempFile("photo-", ".$suffix", folder)
        try {
            source.inputStream().use { input -> copy.outputStream().use { output -> input.copyTo(output) } }
            val intent = if (save) {
                Intent(ctx, SavePhotoActivity::class.java).putExtra("file", copy.absolutePath)
                    .putExtra("name", name).putExtra("mime", mime)
            } else {
                val uri = FileProvider.getUriForFile(ctx, "${ctx.packageName}.fileprovider", copy)
                val share = Intent(Intent.ACTION_SEND).apply {
                    type = mime
                    putExtra(Intent.EXTRA_STREAM, uri)
                    clipData = ClipData.newRawUri("photo", uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                Intent.createChooser(share, "Поделиться")
            }
            ctx.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            return "started"
        } catch (e: Exception) {
            copy.delete()
            throw e
        }
    }
}

/** Android 9 uses the system destination picker without broad storage permission. */
class SavePhotoActivity : AppCompatActivity() {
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
                Toast.makeText(this, if (ok) "Фото сохранено" else "Не удалось сохранить фото", Toast.LENGTH_SHORT).show()
                finish()
            }
        }.start()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState != null) return
        val picker = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = this@SavePhotoActivity.intent.getStringExtra("mime")
            putExtra(Intent.EXTRA_TITLE, this@SavePhotoActivity.intent.getStringExtra("name"))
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
