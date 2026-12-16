package nexus.android

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import java.io.File
import java.io.FileOutputStream

/**
 * Реализация рендера встроенного стикера для [StickerBridge].
 *
 * Формат непрозрачный: фон заливается во весь квадрат, поэтому при
 * перекодировании в JPEG существующим путём отправки
 * (`Session.sendSticker(data:)` → `NXImageTools.squareJPEG`) альфа не даёт
 * чёрных углов. Превью и отправленный стикер выглядят одинаково.
 *
 * Запись атомарная: сначала `<name>.tmp`, затем rename. Если что-то упало,
 * временный файл удаляется, а старый (если был) не считается новым.
 */
object StickerRenderer {
    private const val DEFAULT_SIDE = 512
    private const val MIN_SIDE = 64
    private const val MAX_SIDE = 2048

    /** Эмодзи занимает ~58% стороны квадрата: 300/512, как на iOS. */
    private const val EMOJI_SIZE_RATIO = 300f / 512f

    internal fun renderEmojiTile(path: String, emoji: String, backgroundHex: String, side: Int): Boolean {
        if (emoji.isEmpty() || path.isEmpty()) return false
        val size = if (side in MIN_SIDE..MAX_SIDE) side else DEFAULT_SIDE
        var bitmap: Bitmap? = null
        return try {
            val tile = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
            bitmap = tile
            val canvas = Canvas(tile)
            canvas.drawColor(background(backgroundHex))
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                typeface = Typeface.create("sans-serif", Typeface.NORMAL)
                textSize = size * EMOJI_SIZE_RATIO
                color = Color.BLACK
                textAlign = Paint.Align.LEFT
            }
            // Центрируем глиф по ширине и по середине вертикальных метрик
            // шрифта: у цветных эмодзи большие ascent/descent, и без поправки
            // картинка уезжает вниз.
            val textWidth = paint.measureText(emoji)
            val metrics = paint.fontMetrics
            val baseline = size / 2f - (metrics.ascent + metrics.descent) / 2f
            canvas.drawText(emoji, (size - textWidth) / 2f, baseline, paint)
            writePng(tile, File(path))
        } catch (t: Throwable) {
            false
        } finally {
            bitmap?.recycle()
        }
    }

    /** "#FFRRGGBB" из цвета фона; некорректный hex — нейтральный серый. */
    private fun background(hex: String): Int = try {
        val clean = hex.trim().removePrefix("#").takeLast(6).padStart(6, '0')
        Color.parseColor("#FF$clean")
    } catch (t: Throwable) {
        Color.rgb(242, 242, 242)
    }

    private fun writePng(bitmap: Bitmap, file: File): Boolean {
        val parent = file.parentFile
        if (parent != null && !parent.exists()) parent.mkdirs()
        val tmp = File(file.absolutePath + ".tmp")
        val written = try {
            FileOutputStream(tmp).use { out -> bitmap.compress(Bitmap.CompressFormat.PNG, 100, out) }
        } catch (t: Throwable) {
            false
        }
        if (!written) {
            tmp.delete()
            return false
        }
        if (file.exists() && !file.delete()) {
            tmp.delete()
            return false
        }
        if (!tmp.renameTo(file)) {
            tmp.delete()
            return false
        }
        return true
    }
}
