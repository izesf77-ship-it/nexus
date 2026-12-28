package nexus.android

import android.animation.ValueAnimator
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ImageDecoder
import android.graphics.drawable.AnimatedImageDrawable
import android.graphics.drawable.Drawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

// Only validated WebP from the content-addressed catalog reaches this decoder.
// No file or URL parameters. One frame in flight per visible cell.
internal object StickerMotion {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newFixedThreadPool(2)
    private val live = ConcurrentHashMap<String, Player>()

    fun start(key: String, data: String, side: Int): Boolean {
        if (Build.VERSION.SDK_INT < 28 || !ValueAnimator.areAnimatorsEnabled() ||
            side !in 1..320 || data.length > 700000 || live.size >= 24) return false
        val player = Player(side)
        if (live.putIfAbsent(key, player) != null) return false
        worker.execute {
            try {
                if (live[key] !== player) return@execute
                val bytes = Base64.decode(data, Base64.NO_WRAP)
                val image = ImageDecoder.decodeDrawable(ImageDecoder.createSource(ByteBuffer.wrap(bytes))) { decoder, info, _ ->
                    check(info.mimeType == "image/webp" && info.isAnimated)
                    check(info.size.width in 1..512 && info.size.height in 1..512)
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    decoder.setTargetSize(side, side)
                } as AnimatedImageDrawable
                main.post { if (live[key] === player) player.attach(image) }
            } catch (_: Exception) { stop(key) }
        }
        return true
    }
    fun read(key: String): String = live[key]?.next?.getAndSet(null) ?: ""
    fun stop(key: String): Boolean {
        val player = live.remove(key) ?: return false
        main.post { player.dispose() }
        return true
    }
    private class Player(val size: Int) : Drawable.Callback {
        val next = java.util.concurrent.atomic.AtomicReference<String?>()
        private var drawable: Drawable? = null
        private val bitmap by lazy { Bitmap.createBitmap(size,size,Bitmap.Config.ARGB_8888) }
        private val writing = AtomicBoolean(false)
        fun attach(image: Drawable) {
            drawable=image
            image.callback=this
            image.setBounds(0,0,size,size)
            (image as android.graphics.drawable.Animatable).start()
            invalidateDrawable(image)
        }
        fun dispose() {
            main.removeCallbacksAndMessages(this)
            (drawable as? android.graphics.drawable.Animatable)?.stop()
            drawable?.callback=null
            drawable=null
        }
        override fun scheduleDrawable(who: Drawable, what: Runnable, time: Long) {
            main.postAtTime(what,this,time)
        }
        override fun unscheduleDrawable(who: Drawable, what: Runnable) { main.removeCallbacks(what,this) }
        override fun invalidateDrawable(who: Drawable) {
            if (who !== drawable) return
            main.removeCallbacks(draw)
            main.postDelayed(draw, 16)
        }
        private val draw=object:Runnable {
            override fun run() {
                val image=drawable ?: return
                if (next.get()!=null || !writing.compareAndSet(false,true)) {
                    main.postDelayed(this,35)
                    return
                }
                bitmap.eraseColor(Color.TRANSPARENT)
                image.draw(Canvas(bitmap))
                worker.execute {
                    try {
                        val bytes=ByteArrayOutputStream()
                        if (bitmap.compress(Bitmap.CompressFormat.PNG,100,bytes))
                            next.set(Base64.encodeToString(bytes.toByteArray(),Base64.NO_WRAP))
                    } finally { writing.set(false) }
                }
            }
        }
    }
}
