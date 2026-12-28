package nexus.android

/**
 * Android-часть системы стикеров: рендер встроенных emoji-плиток в PNG.
 *
 * Swift в Fuse-режиме не может рисовать android.graphics.Bitmap, поэтому
 * встроенные стикеры рисует Kotlin, а Swift (`AndroidStickerStore`) только
 * просит положить PNG по пути и потом читает файл. Это тот же приём, что у
 * MediaBridge: через границу ходят строки/числа/Boolean, а не байты.
 *
 * Контекст Android здесь не нужен: Canvas/Paint/Bitmap и системный
 * emoji-шрифт доступны без Context, поэтому отдельный attach из Main.kt не
 * требуется. Файл пишется по абсолютному пути, который даёт Swift (каталог
 * приложения).
 *
 * Каталог (какие паки/эмодзи/цвета рисовать) живёт в Swift — он общий по
 * смыслу с iOS-каталогом (ios/Nexus/Features/StickerBuiltIn.swift): id,
 * названия и последовательность эмодзи там обязаны совпадать. Kotlin лишь
 * исполняет рецепт «эмодзи на однотонном фоне 512×512».
 *
 * Анимированных стикеров (Lottie/TGS/WebP) нет: только статичный PNG.
 */
class StickerBridge private constructor() {
    // Skip Reflector uses companionObjectInstance for Swift static calls.
    companion object {
        @JvmStatic fun startWebp(key:String,data:String,side:Int):Boolean=StickerMotion.start(key,data,side)
        @JvmStatic fun readWebp(key:String):String=StickerMotion.read(key)
        @JvmStatic fun stopWebp(key:String):Boolean=StickerMotion.stop(key)
        /**
         * Рисует PNG 512×512 (или side из допустимого диапазона): однотонный фон
         * `backgroundHex` (RRGGBB) и эмодзи по центру. true — файл записан.
         * Вызывается со Swift-стороны через AnyDynamicObject.
         */
        @JvmStatic
        fun renderEmojiTile(path: String, emoji: String, backgroundHex: String, side: Int): Boolean =
            StickerRenderer.renderEmojiTile(path, emoji, backgroundHex, side)

        /** Честная проверка, что классы рендера доступны (диагностика/тесты). */
        @JvmStatic
        fun isAvailable(): Boolean = try {
            Class.forName("android.graphics.Bitmap")
            true
        } catch (t: Throwable) {
            false
        }
    }
}
