package nexus.android

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import java.io.File
import java.io.FileOutputStream

/**
 * Системный выбор изображений.
 *
 * Отдельная активность, а не реестр результатов в Swift: реестр требует
 * объекта Activity, которого у нативного Swift нет, а результат всё равно
 * надо вернуть в уже запущенное приложение. Здесь результат кладётся в
 * MediaBridge, и Swift забирает его ближайшим опросом.
 *
 * Разрешение на галерею не нужно: GetContent отдаёт только выбранный файл.
 */
class MediaPickActivity : AppCompatActivity() {
    private val picker = registerForActivityResult(ActivityResultContracts.GetContent()) { uri: Uri? ->
        if (uri == null) {
            finish()
            return@registerForActivityResult
        }
        val path = copyToCache(uri)
        if (path != null) {
            MediaBridge.postPicked(path)
        } else {
            MediaBridge.postPickerError("galleryError", "Не удалось прочитать выбранный файл")
        }
        finish()
    }

    private val videoPicker = registerForActivityResult(ActivityResultContracts.GetContent()) { uri ->
        val request = intent.getStringExtra("videoRequest") ?: return@registerForActivityResult
        if (uri == null) {
            MediaBridge.postFeedImages(request, emptyList())
            finish()
            return@registerForActivityResult
        }
        Thread {
            var partial: File? = null
            var tooLarge = false
            try {
                val file = File.createTempFile("post-", ".mp4", cacheDir)
                partial = file
                checkNotNull(contentResolver.openInputStream(uri)).use { input ->
                    file.outputStream().use { output ->
                        val buffer = ByteArray(65536)
                        while (true) {
                            val count = input.read(buffer)
                            if (count < 0) break
                            if (output.channel.position() + count > 64L * 1024 * 1024) {
                                tooLarge = true
                                throw java.io.IOException()
                            }
                            output.write(buffer, 0, count)
                        }
                    }
                }
                MediaBridge.postFeedImages(request, listOf(file.absolutePath))
            } catch (_: Exception) {
                partial?.delete()
                MediaBridge.postPickerError(request, if (tooLarge) "Видео должно быть не больше 64 МБ." else "Не удалось открыть видео")
            }
            runOnUiThread { finish() }
        }.start()
    }

    private val feedPicker = registerForActivityResult(ActivityResultContracts.GetMultipleContents()) { uris ->
        val request = intent.getStringExtra("feedRequest") ?: return@registerForActivityResult
        val maximum = intent.getIntExtra("maximum", 4)
        val profile = intent.getBooleanExtra("profile", false)
        if (uris.size > maximum) {
            MediaBridge.postPickerError(request, "Можно выбрать не больше $maximum фото")
            finish()
            return@registerForActivityResult
        }
        Thread {
            val photos = mutableListOf<File>()
            try {
                for (uri in uris) {
                    val raw = File.createTempFile("feed-", ".bin", cacheDir)
                    try {
                        contentResolver.openInputStream(uri)!!.use { input ->
                            raw.outputStream().use { output ->
                                val buffer = ByteArray(32768)
                                while (true) {
                                    val count = input.read(buffer)
                                    if (count < 0) break
                                    check(output.channel.position() + count <= 64L * 1024 * 1024)
                                    output.write(buffer, 0, count)
                                }
                            }
                        }
                        val sticker = request.startsWith("stickers-")
                        val jpeg = File.createTempFile("feed-", if (sticker) ".png" else ".jpg", cacheDir)
                        photos.add(jpeg)
                        if (sticker) {
                            check(MediaBridge.squarePng(raw.absolutePath, jpeg.absolutePath, 512))
                        } else if (profile) {
                            check(MediaBridge.profileJpeg(raw.absolutePath, jpeg.absolutePath))
                        } else {
                            check(MediaBridge.resizeJpeg(raw.absolutePath, jpeg.absolutePath, 2048, 82))
                        }
                    } finally {
                        raw.delete()
                    }
                }
                if (intent.getBooleanExtra("crop",false) && photos.size == 1) {
                    val photo = photos.single()
                    val bitmap = checkNotNull(android.graphics.BitmapFactory.decodeFile(photo.absolutePath))
                    photo.delete()
                    runOnUiThread {
                        if (!isFinishing && !isDestroyed) {
                            ProfileCrop(this,bitmap) { output ->
                                if (output == null) {
                                    MediaBridge.postFeedImages(request, emptyList())
                                } else {
                                    val saved = runCatching {
                                        photo.outputStream().use { output.compress(android.graphics.Bitmap.CompressFormat.JPEG,88,it) }
                                    }.getOrDefault(false)
                                    if (saved) MediaBridge.postFeedImages(request,listOf(photo.absolutePath))
                                    else {
                                        photo.delete()
                                        MediaBridge.postPickerError(request,"Не удалось сохранить фото")
                                    }
                                }
                                finish()
                            }.present()
                        }
                    }
                    return@Thread
                }
                MediaBridge.postFeedImages(request, photos.map { it.absolutePath })
            } catch (_: Exception) {
                photos.forEach { it.delete() }
                MediaBridge.postPickerError(request, "Не удалось подготовить фото")
            }
            runOnUiThread { finish() }
        }.start()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) {
            if (intent.hasExtra("videoRequest")) {
                videoPicker.launch("video/*")
            } else if (intent.hasExtra("feedRequest")) {
                feedPicker.launch("image/*")
            } else {
                picker.launch("image/*")
            }
        }
    }

    /** Галерея может отдать content:// с правом только на один сеанс, поэтому
     *  файл сразу копируется в кэш приложения. */
    private fun copyToCache(uri: Uri): String? = try {
        val name = "pick-${System.currentTimeMillis()}.bin"
        val file = File(cacheDir, name)
        contentResolver.openInputStream(uri)?.use { input ->
            FileOutputStream(file).use { output -> input.copyTo(output) }
        } ?: return null
        file.absolutePath
    } catch (e: Exception) {
        null
    }
}
