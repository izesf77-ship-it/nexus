package nexus.android

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.net.Uri
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileOutputStream

/**
 * Платформенная часть Android-клиента.
 *
 * Swift в Fuse-режиме компилируется в нативный код и не может импортировать
 * классы Java/Kotlin (`import android.graphics.Bitmap` не существует как
 * модуль). Поэтому всё, что требует android.*, живёт здесь, в Kotlin, а Swift
 * зовёт эти функции через AnyDynamicObject.
 *
 * Границы специально простые: строки, числа и Boolean. Байты через границу не
 * ходят — картинка читается из файла и пишется в файл, потому что JVM-массив
 * байт в Swift не превращается без моста.
 *
 * Асинхронные результаты (галерея, запись кружка) складываются в events и
 * забираются методом takeEvent(): Swift опрашивает его, пока экран активен.
 * Это надёжнее, чем onNewIntent: активность возвращается в уже запущенное
 * приложение, и никакой широковещательный канал для этого не нужен.
 */
class MediaBridge private constructor() {
    // Skip Reflector uses companionObjectInstance for Swift static calls.
    companion object {
        private var context: Context? = null
        @JvmStatic fun copyRecovery(text: String): Boolean {
            val ctx = context ?: return false
            if (text.isBlank()) return false
            return RecoveryClipboard.copy(ctx, text)
        }
        @JvmStatic fun pushToken(): String = context?.let { NexusPush.token(it) }.orEmpty()
        @JvmStatic fun chatBackEnabled(enabled: Boolean): Boolean {
            val activity = host.get() as? MainActivity ?: return false
            activity.runOnUiThread { activity.chatBack.isEnabled = enabled }
            return true
        }
        @JvmStatic fun pushSettings(): Boolean = NexusPush.settings()
        @JvmStatic fun pushRegistered(active: Boolean): Boolean {
            val c = context ?: return false
            NexusPush.setRegistered(c, active)
            return true
        }

        private var recorder: MediaRecorder? = null
        private var player: MediaPlayer? = null
        private val events = java.util.Collections.synchronizedList(mutableListOf<String>())
        private var host = java.lang.ref.WeakReference<android.app.Activity>(null)

        // A foreground call has its own Activity. Do not vibrate in the
        // background or override the phone's touch feedback setting.
        private var callHost = java.lang.ref.WeakReference<android.app.Activity>(null)
        fun callVisible(activity: android.app.Activity, visible: Boolean) {
            if (visible) callHost = java.lang.ref.WeakReference(activity)
            else if (callHost.get() === activity) callHost.clear()
        }

        @JvmStatic
        fun feedback(kind: String): Boolean {
            val main = host.get() ?: return false
            main.runOnUiThread {
                val activity = callHost.get()?.takeIf { it.hasWindowFocus() } ?: main
                if (activity.hasWindowFocus() && !activity.isFinishing && !activity.isDestroyed) {
                    val effect = if (android.os.Build.VERSION.SDK_INT >= 30) {
                        when (kind) {
                            "success" -> android.view.HapticFeedbackConstants.CONFIRM
                            "error" -> android.view.HapticFeedbackConstants.REJECT
                            else -> android.view.HapticFeedbackConstants.VIRTUAL_KEY
                        }
                    } else if (kind == "error") android.view.HapticFeedbackConstants.LONG_PRESS
                    else android.view.HapticFeedbackConstants.VIRTUAL_KEY
                    activity.window.decorView.performHapticFeedback(effect)
                }
            }
            return true
        }

        @JvmStatic
        fun themeQR(link: String): String {
            // The input is ASCII. Version 40-L in byte mode holds 2953 bytes.
            if (link.length > 2953 || !link.startsWith("nexus://theme/")) return ""
            return try {
                val matrix = com.google.zxing.qrcode.QRCodeWriter().encode(
                    link, com.google.zxing.BarcodeFormat.QR_CODE, 900, 900
                )
                val bitmap = Bitmap.createBitmap(matrix.width, matrix.height, Bitmap.Config.RGB_565)
                try {
                    val row = IntArray(matrix.width)
                    for (y in 0 until matrix.height) {
                        for (x in row.indices) {
                            row[x] = if (matrix.get(x, y)) android.graphics.Color.BLACK else android.graphics.Color.WHITE
                        }
                        bitmap.setPixels(row, 0, row.size, 0, y, row.size, 1)
                    }
                    val stream = java.io.ByteArrayOutputStream()
                    bitmap.compress(Bitmap.CompressFormat.PNG, 100, stream)
                    android.util.Base64.encodeToString(stream.toByteArray(), android.util.Base64.NO_WRAP)
                } finally {
                    bitmap.recycle()
                }
            } catch (_: Exception) { "" }
        }

        /** Вызывается из MainActivity.onCreate: без контекста не запустить ни
         *  галерею, ни камеру. */
        @JvmStatic
        fun attach(ctx: Context) {
            context = ctx.applicationContext
            if (ctx is android.app.Activity) host = java.lang.ref.WeakReference(ctx)
        }

        // ---------------------------------------------------------------- images

        @JvmStatic
        fun imageWidth(path: String): Int = decode(path, null)?.width ?: 0

        @JvmStatic
        fun imageHeight(path: String): Int = decode(path, null)?.height ?: 0

        // Decode at bounded resolution, apply EXIF orientation, discard metadata.
        fun profileJpeg(src: String, dst: String): Boolean {
            val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(src, options)
            if (options.outWidth <= 0 || options.outHeight <= 0) return false
            var sample = 1
            val longer = maxOf(options.outWidth, options.outHeight)
            while (longer / sample > 3000) sample *= 2
            options.inSampleSize = sample
            options.inJustDecodeBounds = false
            val original = BitmapFactory.decodeFile(src, options) ?: return false
            val rotation = runCatching {
                android.media.ExifInterface(src).getAttributeInt(android.media.ExifInterface.TAG_ORIENTATION, 1)
            }.getOrDefault(1)
            val matrix = Matrix().apply {
                when (rotation) {
                    2 -> setScale(-1f, 1f)
                    3 -> setRotate(180f)
                    4 -> setScale(1f, -1f)
                    5 -> { setRotate(90f); postScale(-1f, 1f) }
                    6 -> setRotate(90f)
                    7 -> { setRotate(-90f); postScale(-1f, 1f) }
                    8 -> setRotate(-90f)
                }
            }
            val scaled = scale(original,1600)
            if (scaled !== original) original.recycle()
            val upright = Bitmap.createBitmap(scaled,0,0,scaled.width,scaled.height,matrix,true)
            if (upright !== scaled) scaled.recycle()
            return try { writeJpeg(upright,dst,86) } finally { upright.recycle() }
        }

        /** Уменьшает по длинной стороне и перекодирует в JPEG. */
        @JvmStatic
        fun resizeJpeg(src: String, dst: String, maxDim: Int, quality: Int): Boolean {
            val bitmap = decode(src, maxDim) ?: return false
            val scaled = scale(bitmap, maxDim)
            return writeJpeg(scaled, dst, quality)
        }

        /** Миниатюра, которая обязана влезть в лимит MLS-конверта. */
        @JvmStatic
        fun thumbnailJpeg(src: String, dst: String, maxDim: Int, maxBytes: Int): Boolean {
            val bitmap = decode(src, maxDim) ?: return false
            val scaled = scale(bitmap, maxDim)
            var quality = 82
            while (quality >= 30) {
                val bytes = compress(scaled, quality) ?: return false
                if (bytes.size <= maxBytes || quality == 30) {
                    return writeBytes(bytes, dst)
                }
                quality -= 8
            }
            return false
        }

        /** Квадрат для стикера: центр, обрезка, ровные стороны. */
        @JvmStatic
        fun squareJpeg(src: String, dst: String, side: Int, quality: Int): Boolean {
            val bitmap = decode(src, null) ?: return false
            val edge = minOf(bitmap.width, bitmap.height)
            if (edge <= 0) return false
            val x = (bitmap.width - edge) / 2
            val y = (bitmap.height - edge) / 2
            val cropped = Bitmap.createBitmap(bitmap, x, y, edge, edge)
            val scaled = Bitmap.createScaledBitmap(cropped, side, side, true)
            return writeJpeg(scaled, dst, quality)
        }

        /**
         * Квадрат для стикера с сохранением альфа-канала. В отличие от
         * [squareJpeg] не заливает фон и пишет PNG, поэтому прозрачный стикер
         * остаётся прозрачным при отправке через MLS/media-E2EE.
         */
        @JvmStatic
        fun squarePng(src: String, dst: String, side: Int): Boolean {
            val bitmap = decode(src, null) ?: return false
            val edge = minOf(bitmap.width, bitmap.height)
            if (edge <= 0) return false
            val x = (bitmap.width - edge) / 2
            val y = (bitmap.height - edge) / 2
            val cropped = Bitmap.createBitmap(bitmap, x, y, edge, edge)
            val scaled = Bitmap.createScaledBitmap(cropped, side, side, true)
            return writePng(scaled, dst)
        }

        /**
         * Прозрачная PNG-миниатюра, которая обязана влезть в один MLS-конверт.
         * Уменьшаем сторону, а не меняем формат: иначе alpha потеряется.
         */
        @JvmStatic
        fun thumbnailPng(src: String, dst: String, maxDim: Int, maxBytes: Int): Boolean {
            var dimension = maxDim
            repeat(5) {
                val bitmap = decode(src, dimension) ?: return false
                val scaled = scale(bitmap, dimension)
                val bytes = compressPng(scaled) ?: return false
                if (bytes.size <= maxBytes) return writeBytes(bytes, dst)
                dimension = maxOf(24, (dimension * 0.72).toInt())
            }
            return false
        }

        // ----------------------------------------------------------------- video

        @JvmStatic
        fun videoWidth(path: String): Int = videoMeta(path, MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)

        @JvmStatic
        fun videoHeight(path: String): Int = videoMeta(path, MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)

        @JvmStatic
        fun videoRotation(path: String): Int = videoMeta(path, MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)

        @JvmStatic
        fun videoDuration(path: String): Double {
            val ms = videoMeta(path, MediaMetadataRetriever.METADATA_KEY_DURATION)
            return ms / 1000.0
        }

        /** Кадр из начала ролика, повёрнутый по метаданным и приведённый к
         *  квадрату (кружок) или к длинной стороне maxDim. */
        @JvmStatic
        fun videoThumbnail(src: String, dst: String, maxDim: Int, square: Boolean): Boolean {
            val retriever = MediaMetadataRetriever()
            return try {
                retriever.setDataSource(src)
                val frame = retriever.getFrameAtTime(0) ?: return false
                val rotation = videoMeta(src, MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                val upright = rotate(frame, rotation)
                val prepared = if (square) cropSquare(upright, maxDim) else scale(upright, maxDim)
                writeJpeg(prepared, dst, 82)
            } catch (e: Exception) {
                false
            } finally {
                try { retriever.release() } catch (e: Exception) { }
            }
        }

        @JvmStatic
        fun openVideoNoteRecorder(path: String): Boolean {
            val activity = host.get() as? MainActivity
            if (activity == null) {
                postVideoError("Откройте чат ещё раз")
                return false
            }
            activity.runOnUiThread { activity.roundVideo.open(path) }
            return true
        }

        /**
         * Copies the same brand mark iOS uses (LaunchMark@3x) from the native
         * drawable into cache and returns its path. SwiftUI cannot import
         * android.graphics, so it decodes the bytes via UIImage(data:).
         */
        @JvmStatic
        fun launchLogoPath(): String? {
            val ctx = context ?: return null
            return try {
                val resId = ctx.resources.getIdentifier("nexus_launch_logo", "drawable", ctx.packageName)
                if (resId == 0) return null
                val file = File(ctx.cacheDir, "nexus-launch-logo.png")
                if (!file.exists() || file.length() == 0L) {
                    ctx.resources.openRawResource(resId).use { input ->
                        FileOutputStream(file).use { output -> input.copyTo(output) }
                    }
                }
                file.absolutePath
            } catch (_: Exception) {
                null
            }
        }

        @JvmStatic
        fun openVideoPlayer(path: String, round: Boolean): Boolean {
            val intent = Intent().apply {
                setClassName(packageName(), "nexus.android.VideoNotePlayerActivity")
                putExtra("path", path)
                putExtra("round", round)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            return start(intent, null)
        }

        // ----------------------------------------------------------------- voice

        @JvmStatic
        fun startVoice(path: String): Boolean {
            cancelVoice()
            val media = MediaRecorder()
            return try {
                media.setAudioSource(MediaRecorder.AudioSource.MIC)
                media.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                media.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                media.setAudioChannels(1)
                media.setAudioSamplingRate(44100)
                media.setAudioEncodingBitRate(64000)
                media.setOutputFile(path)
                media.prepare()
                media.start()
                recorder = media
                true
            } catch (e: Exception) {
                try { media.release() } catch (ignored: Exception) { }
                false
            }
        }

        /** Пик амплитуды с прошлого вызова, 0..32767. Swift рисует по нему волну. */
        @JvmStatic
        fun voiceAmplitude(): Int = try {
            recorder?.maxAmplitude ?: 0
        } catch (e: Exception) {
            0
        }

        @JvmStatic
        fun stopVoice(): Boolean {
            val media = recorder ?: return false
            recorder = null
            return try {
                media.stop()
                media.release()
                true
            } catch (e: Exception) {
                // Кодек не успел отдать кадр — файла нет, и это не ошибка экрана.
                try { media.reset() } catch (ignored: Exception) { }
                try { media.release() } catch (ignored: Exception) { }
                false
            }
        }

        @JvmStatic
        fun cancelVoice(): Boolean {
            val media = recorder ?: return false
            recorder = null
            try { media.reset() } catch (e: Exception) { }
            try { media.release() } catch (e: Exception) { }
            return true
        }

        @JvmStatic
        fun startVoicePlayback(path: String): Boolean {
            stopVoicePlayback()
            val media = MediaPlayer()
            return try {
                media.setDataSource(path)
                media.prepare()
                media.start()
                player = media
                true
            } catch (e: Exception) {
                try { media.release() } catch (ignored: Exception) { }
                false
            }
        }

        @JvmStatic
        fun pauseVoice(paused: Boolean): Boolean {
            val active = player ?: return false
            return try {
                if (paused) active.pause() else active.start()
                true
            } catch (_: IllegalStateException) { false }
        }

        @JvmStatic
        fun setVoiceRate(percent: Long): Boolean {
            val active = player ?: return false
            if (percent != 100L && percent != 150L && percent != 200L) return false
            return try {
                // Setting a non-zero PlaybackParams speed resumes a paused MediaPlayer.
                val wasPlaying = active.isPlaying
                active.playbackParams = active.playbackParams.setSpeed(percent / 100f)
                if (!wasPlaying) active.pause()
                true
            } catch (_: RuntimeException) { false }
        }

        @JvmStatic
        fun voicePositionMs(): Long = try { player?.currentPosition?.toLong() ?: 0L } catch (e: Exception) { 0L }

        @JvmStatic
        fun voiceDurationMs(): Long = try { player?.duration?.toLong() ?: 0L } catch (e: Exception) { 0L }

        @JvmStatic
        fun voiceIsPlaying(): Boolean = try { player?.isPlaying ?: false } catch (e: Exception) { false }

        @JvmStatic
        fun seekVoice(ms: Long): Boolean {
            return try {
                player?.seekTo(ms.toInt())
                true
            } catch (e: Exception) {
                false
            }
        }

        @JvmStatic
        fun stopVoicePlayback(): Boolean {
            val media = player ?: return false
            player = null
            try { media.stop() } catch (e: Exception) { }
            try { media.release() } catch (e: Exception) { }
            return true
        }

        // ---------------------------------------------------------------- picker

        /** Открывает системную галерею. Результат придёт событием kind=picked. */
        @JvmStatic
        fun pickImage(): Boolean {
            val intent = Intent().apply {
                setClassName(packageName(), "nexus.android.MediaPickActivity")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            return start(intent, "galleryError")
        }


        @JvmStatic
        fun saveRecoveryDocument(document: String): Boolean {
            val main = host.get() as? MainActivity ?: return false
            main.runOnUiThread { main.recoveryExport.start(document) }
            return true
        }

        @JvmStatic
        fun cancelRecoveryDocument(): Boolean {
            val main = host.get() as? MainActivity ?: return false
            main.runOnUiThread { main.recoveryExport.clear() }
            return true
        }

        @JvmStatic
        fun localTranscript(command: String, token: String, language: String, value: String): String {
            val ctx = context ?: return "unavailable"
            return LocalTranscript.command(ctx, command, token, language, value)
        }

        @JvmStatic
        fun localReminder(id: String, epoch: String): Boolean {
            val c = context ?: return false
            return LocalReminder.update(c, id, epoch.toLongOrNull() ?: return false)
        }

        @JvmStatic
        fun localTranslation(request: String, source: String, from: String, to: String): Boolean {
            if (source.isBlank() || source.length > 16000 || from == to ||
                from !in listOf("en","ru") || to !in listOf("en","ru")) return false
            return try {
                val options = com.google.mlkit.nl.translate.TranslatorOptions.Builder()
                    .setSourceLanguage(from).setTargetLanguage(to).build()
                val translator = com.google.mlkit.nl.translate.Translation.getClient(options)
                translator.downloadModelIfNeeded().onSuccessTask { translator.translate(source) }
                    .addOnCompleteListener { result ->
                        translator.close()
                        postPickerError(request, if (result.isSuccessful) result.result.orEmpty() else "")
                    }
                true
            } catch (_: Exception) { false }
        }

        @JvmStatic
        fun confirmScreenLock(request: String): Boolean {
            val intent = Intent().apply {
                setClassName(packageName(), "nexus.android.RecoveryAuthActivity")
                putExtra("request", request)
                putExtra("screenLock", true)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            return start(intent, null)
        }

        @JvmStatic
        fun secureScreen(enabled: Boolean): Boolean {
            val main = host.get() as? MainActivity ?: return false
            main.runOnUiThread {
                val flag = android.view.WindowManager.LayoutParams.FLAG_SECURE
                if (enabled) main.window.addFlags(flag) else main.window.clearFlags(flag)
            }
            return true
        }

        @JvmStatic
        fun confirmRecovery(request: String, rotate: Boolean): Boolean {
            val intent = Intent().apply {
                setClassName(packageName(), "nexus.android.RecoveryAuthActivity")
                putExtra("request", request)
                putExtra("rotate", rotate)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            return start(intent, null)
        }

        @JvmStatic
        fun pickFeedImages(request: String, maximum: Int, profile: Boolean, crop: Boolean): Boolean {
            val intent = Intent().apply {
                setClassName(packageName(), "nexus.android.MediaPickActivity")
                putExtra("feedRequest", request)
                putExtra("maximum", maximum.coerceIn(1, if (profile) 20 else 10))
                putExtra("profile", profile)
                putExtra("crop", crop)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            return start(intent, null)
        }

        @JvmStatic
        fun pickFeedVideo(request: String): Boolean {
            val intent = Intent().apply {
                setClassName(packageName(), "nexus.android.MediaPickActivity")
                putExtra("videoRequest", request)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            return start(intent, null)
        }

        fun postFeedImages(request: String, paths: List<String>) {
            val payload = paths.joinToString("\n")
            events.add("{\"kind\":${quote(request)},\"path\":${quote(payload)}}")
        }

        @JvmStatic
        fun pickAttachments(request: String, source: String): Boolean {
            val intent = Intent().apply {
                val screen = if (source == "camera") "CameraCaptureActivity" else "DocumentPickActivity"
                setClassName(packageName(), "nexus.android.$screen")
                putExtra("request", request)
                putExtra("source", source)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            return start(intent, null)
        }

        /** Версия сборки для экрана настроек: versionName (build) из манифеста. */
        @Suppress("DEPRECATION")
        @JvmStatic
        fun appVersion(): String {
            val ctx = context ?: return ""
            return try {
                val info = ctx.packageManager.getPackageInfo(ctx.packageName, 0)
                val name = info.versionName ?: ""
                val code = if (android.os.Build.VERSION.SDK_INT >= 28) {
                    info.longVersionCode
                } else {
                    info.versionCode.toLong()
                }
                "$name ($code)"
            } catch (e: Exception) {
                ""
            }
        }

        @JvmStatic
        fun composeSupportEmail(): Boolean {
            val ctx = context ?: return false
            return try {
                ctx.startActivity(Intent(Intent.ACTION_SENDTO,
                    android.net.Uri.parse("mailto:support@zoomix-one.ru?subject=NEXUS%20support"))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                true
            } catch (_: Exception) {
                false
            }
        }

        @JvmStatic
        fun shareFeedText(text: String): Boolean {
            val share = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_TEXT, text)
            }
            val chooser = Intent.createChooser(share, "Поделиться").apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            return start(chooser, null)
        }

        @JvmStatic
        fun shareTheme(json: String): Boolean {
            val ctx = context ?: return false
            return try {
                val folder = File(ctx.cacheDir, "themes").apply { mkdirs() }
                val file = File.createTempFile("NEXUS-", ".nexustheme", folder)
                file.writeText(json)
                val uri = FileProvider.getUriForFile(ctx, ctx.packageName + ".fileprovider", file)
                val send = Intent(Intent.ACTION_SEND).apply {
                    type = "application/octet-stream"
                    putExtra(Intent.EXTRA_STREAM, uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                ctx.startActivity(Intent.createChooser(send, "Поделиться темой").apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                })
                true
            } catch (_: Exception) { false }
        }

        @JvmStatic
        fun exportPhoto(path: String, save: Boolean): String {
            val ctx = context ?: return "failed"
            return runCatching { MediaExport.photo(ctx, File(path), save) }.getOrDefault("failed")
        }

        /** Открывает полученный файл во внешнем приложении. Свой просмотрщик
         *  здесь не нужен: PDF, архивы и таблицы читает то приложение, которое
         *  человек уже поставил. */
        @JvmStatic
        fun openFile(path: String, mime: String, name: String): Boolean {
            val ctx = context ?: return false
            return runCatching { MediaExport.openDocument(ctx, File(path), mime, name) }.getOrDefault(false)
        }

        // ---------------------------------------------------------------- events

        /** Забирает накопившиеся события одним JSON-массивом. Пустая строка —
         *  событий нет. */
        @JvmStatic
        fun takeEvents(): String = synchronized(events) {
            if (events.isEmpty()) return@synchronized ""
            val copy = events.joinToString(prefix = "[", postfix = "]", separator = ",")
            events.clear()
            copy
        }

        @JvmStatic
        fun postPicked(path: String) {
            events.add("{\"kind\":\"picked\",\"path\":${quote(path)}}")
        }

        // One event for the entire selection. The router cannot split a batch
        // across polls or deliver an old result to a different picker.
        fun postSelection(request: String, items: org.json.JSONArray) {
            events.add(org.json.JSONObject().put("kind", request).put("selection", items.toString()).toString())
        }

        @JvmStatic
        fun postVideoNote(path: String, duration: Double) {
            events.add("{\"kind\":\"videoNote\",\"path\":${quote(path)},\"duration\":$duration}")
        }

        @JvmStatic
        fun postVideoError(message: String) = postPickerError("videoError", message)

        fun postPickerError(kind: String, message: String) {
            events.add("{\"kind\":${quote(kind)},\"message\":${quote(message)}}")
        }

        // --------------------------------------------------------------- private

        private fun packageName(): String = context?.packageName ?: "com.nexus.messenger.android"

        private fun start(intent: Intent, errorKind: String?): Boolean {
            return try {
                val ctx = checkNotNull(context)
                ctx.startActivity(intent)
                true
            } catch (e: Exception) {
                if (errorKind != null) postPickerError(errorKind, "Не удалось открыть экран")
                false
            }
        }

        private fun quote(value: String): String {
            val escaped = value
                .replace("\\", "\\\\")
                .replace("\"", "\\\"")
                .replace("\n", "\\n")
            return "\"$escaped\""
        }

        private fun decode(path: String, maxDim: Int?): Bitmap? = try {
            val options = BitmapFactory.Options()
            if (maxDim != null && maxDim > 0) {
                options.inJustDecodeBounds = true
                BitmapFactory.decodeFile(path, options)
                options.inSampleSize = sampleSize(options.outWidth, options.outHeight, maxDim)
                options.inJustDecodeBounds = false
            }
            BitmapFactory.decodeFile(path, options)
        } catch (e: Exception) {
            null
        }

        /** Степень двойки, при которой картинка ещё не меньше maxDim: так
         *  декодер читает вчетверо меньше пикселей и не падает по памяти. */
        private fun sampleSize(width: Int, height: Int, maxDim: Int): Int {
            var sample = 1
            var w = width
            var h = height
            while (w / 2 >= maxDim && h / 2 >= maxDim) {
                w /= 2
                h /= 2
                sample *= 2
            }
            return sample
        }

        private fun scale(source: Bitmap, maxDim: Int): Bitmap {
            val longest = maxOf(source.width, source.height)
            if (maxDim <= 0 || longest <= maxDim) return source
            val ratio = maxDim.toDouble() / longest
            val width = maxOf(1, (source.width * ratio).toInt())
            val height = maxOf(1, (source.height * ratio).toInt())
            return Bitmap.createScaledBitmap(source, width, height, true)
        }

        private fun cropSquare(source: Bitmap, side: Int): Bitmap {
            val edge = minOf(source.width, source.height)
            if (edge <= 0) return source
            val x = (source.width - edge) / 2
            val y = (source.height - edge) / 2
            val cropped = Bitmap.createBitmap(source, x, y, edge, edge)
            val target = if (side > 0) minOf(side, edge) else edge
            return Bitmap.createScaledBitmap(cropped, target, target, true)
        }

        private fun rotate(source: Bitmap, degrees: Int): Bitmap {
            if (degrees % 360 == 0) return source
            val matrix = Matrix().apply { postRotate(degrees.toFloat()) }
            return Bitmap.createBitmap(source, 0, 0, source.width, source.height, matrix, true)
        }

        private fun compress(bitmap: Bitmap, quality: Int): ByteArray? = try {
            val out = java.io.ByteArrayOutputStream()
            if (bitmap.compress(Bitmap.CompressFormat.JPEG, quality, out)) out.toByteArray() else null
        } catch (e: Exception) {
            null
        }

        private fun writeJpeg(bitmap: Bitmap, path: String, quality: Int): Boolean {
            val bytes = compress(bitmap, quality) ?: return false
            return writeBytes(bytes, path)
        }

        private fun compressPng(bitmap: Bitmap): ByteArray? = try {
            val out = java.io.ByteArrayOutputStream()
            if (bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)) out.toByteArray() else null
        } catch (e: Exception) {
            null
        }

        private fun writePng(bitmap: Bitmap, path: String): Boolean {
            val bytes = compressPng(bitmap) ?: return false
            return writeBytes(bytes, path)
        }

        private fun writeBytes(bytes: ByteArray, path: String): Boolean = try {
            val file = File(path)
            file.parentFile?.mkdirs()
            FileOutputStream(file).use { it.write(bytes) }
            true
        } catch (e: Exception) {
            false
        }

        private fun videoMeta(path: String, key: Int): Int {
            val retriever = MediaMetadataRetriever()
            return try {
                retriever.setDataSource(path)
                retriever.extractMetadata(key)?.toIntOrNull() ?: 0
            } catch (e: Exception) {
                0
            } finally {
                try { retriever.release() } catch (e: Exception) { }
            }
        }
    }
}
