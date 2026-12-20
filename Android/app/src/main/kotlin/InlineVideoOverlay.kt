package nexus.android

import android.app.Activity
import android.content.Context
import android.graphics.Color
import android.graphics.Outline
import android.graphics.SurfaceTexture
import android.media.MediaPlayer
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.view.ViewGroup
import android.view.ViewOutlineProvider
import android.view.animation.DecelerateInterpolator
import android.widget.FrameLayout
import android.widget.TextView
import java.lang.ref.WeakReference
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Встроенный плеер видеосообщений («кружков») поверх текущей Activity.
 *
 * Отдельная Activity для кружка больше не открывается: SwiftUI-пузырёк
 * сообщает через [MediaBridge]-соседа (AnyDynamicObject) свой глобальный
 * прямоугольник, а этот объект кладёт прозрачный TextureView ровно поверх
 * него в android.R.id.content. Внутри — TextureView с овальной маской,
 * MediaPlayer с зацикливанием и кадрированием `SCALE_TO_FIT_WITH_CROPPING`,
 * поэтому круг выглядит так же, как квадратная миниатюра.
 *
 * Взаимодействие:
 *  - тап по кружку — пауза/продолжить (обрабатывает сам оверлей);
 *  - при воспроизведении картинка плавно увеличивается до [playScale],
 *    на паузе возвращается к 1.0;
 *  - уход окна в фон ставит на паузу, уничтожение/отсоединение вида
 *    освобождает MediaPlayer;
 *  - одновременно живёт только один оверлей: старт нового останавливает
 *    предыдущий.
 *
 * Все методы, меняющие состояние, выполняются на главном потоке; Swift
 * читает только @Volatile-поля через [status].
 */
class InlineVideoOverlay private constructor() {
    // Skip Reflector uses companionObjectInstance for Swift static calls.
    companion object {
        private val handler = Handler(Looper.getMainLooper())

        private var activityRef: WeakReference<Activity>? = null
        private var container: InlineOverlayLayout? = null
        private var texture: TextureView? = null
        private var playIcon: TextView? = null
        private var player: MediaPlayer? = null
        private var pendingPath: String? = null
        private var density = 1f
        private var playScale = 1.08f

        /** Плеер подготовлен (можно pause/start). Только главный поток. */
        private var prepared = false
        /** Пользователь хочет, чтобы кружок играл; сбрасывается паузой/фоном. */
        private var wantPlaying = false

        @Volatile private var activeId: String? = null
        @Volatile private var playing = false
        @Volatile private var failedId: String? = null

        /** Вызывается из MainActivity.onCreate (через MediaBridge.attach). */
        @JvmStatic
        fun attach(activity: Activity?) {
            activityRef = activity?.let { WeakReference(it) }
        }

        /**
         * Показать/перезапустить кружок поверх пузыря. Координаты — в точках
         * SwiftUI (dp), начало — левый верхний угол окна.
         */
        @JvmStatic
        fun show(
            id: String,
            path: String,
            x: Double,
            y: Double,
            width: Double,
            height: Double,
            scale: Double
        ): Boolean {
            val activity = activityRef?.get() ?: return false
            if (activity.isFinishing || activity.isDestroyed) return false
            runOnUi {
                showOnUi(
                    activity, id, path,
                    x.toFloat(), y.toFloat(), width.toFloat(), height.toFloat(), scale.toFloat()
                )
            }
            return true
        }

        /** Переместить оверлей вслед за пузырём (прокрутка, клавиатура, поворот). */
        @JvmStatic
        fun move(id: String, x: Double, y: Double, width: Double, height: Double): Boolean {
            runOnUi {
                if (activeId == id) {
                    moveOnUi(x.toFloat(), y.toFloat(), width.toFloat(), height.toFloat())
                }
            }
            return true
        }

        /** Тап, пришедший из SwiftUI (страховка, если оверлей ещё не перехватил). */
        @JvmStatic
        fun toggle(id: String): Boolean {
            runOnUi { if (activeId == id) toggleOnUi() }
            return true
        }

        @JvmStatic
        fun hide(id: String): Boolean {
            runOnUi { if (activeId == id) stopOnUi() }
            return true
        }

        @JvmStatic
        fun hideAll(): Boolean {
            runOnUi { stopOnUi() }
            return true
        }

        /**
         * Состояние для Swift: "idle" | "loading" | "playing" | "paused" | "error".
         * "error" приходит один раз для упавшего id; следующий show его сбрасывает.
         */
        @JvmStatic
        fun status(id: String): String {
            if (failedId == id) return "error"
            if (activeId != id) return "idle"
            if (playing) return "playing"
            return if (prepared) "paused" else "loading"
        }

        // ------------------------------------------------------------- главный поток

        private fun runOnUi(block: () -> Unit) {
            if (Looper.myLooper() == Looper.getMainLooper()) block() else handler.post(block)
        }

        private fun showOnUi(
            activity: Activity,
            id: String,
            path: String,
            x: Float,
            y: Float,
            width: Float,
            height: Float,
            scale: Float
        ) {
            if (activeId == id && container != null) {
                moveOnUi(x, y, width, height)
                return
            }
            stopOnUi()
            failedId = null
            val content = activity.findViewById<ViewGroup>(android.R.id.content) ?: return

            density = activity.resources.displayMetrics.density
            playScale = scale.coerceIn(1.0f, 1.25f)
            pendingPath = path
            prepared = false
            playing = false
            wantPlaying = true
            activeId = id

            val overlay = InlineOverlayLayout(activity)
            overlay.clipChildren = false
            overlay.setBackgroundColor(Color.TRANSPARENT)
            overlay.isClickable = true
            overlay.contentDescription = "Видеосообщение"
            overlay.setOnClickListener { toggleOnUi() }
            overlay.onWindowHidden = { pauseOnUi() }
            overlay.onDetached = { if (container === overlay) stopOnUi() }
            overlay.alpha = 0f

            val surfaceView = TextureView(activity)
            surfaceView.clipToOutline = true
            surfaceView.outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) {
                    // Круговая маска: овал по границам TextureView.
                    outline.setOval(0, 0, view.width, view.height)
                }
            }
            surfaceView.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                override fun onSurfaceTextureAvailable(surface: SurfaceTexture, width: Int, height: Int) {
                    if (activeId == id) openPlayer(surface)
                }

                override fun onSurfaceTextureSizeChanged(surface: SurfaceTexture, width: Int, height: Int) = Unit

                override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean {
                    releasePlayer()
                    return true
                }

                override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit
            }
            overlay.addView(surfaceView, FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            ))

            val icon = TextView(activity).apply {
                text = "▶"
                setTextColor(Color.WHITE)
                textSize = 22f
                gravity = Gravity.CENTER
                setShadowLayer(6f, 0f, 2f, 0x99000000.toInt())
                visibility = View.GONE
                isClickable = false
                isFocusable = false
            }
            overlay.addView(icon, FrameLayout.LayoutParams(dp(52f), dp(52f), Gravity.CENTER))

            val speedButton = TextView(activity).apply {
                text = "1×"
                contentDescription = "Скорость воспроизведения 1×"
                setTextColor(Color.WHITE)
                textSize = 15f
                gravity = Gravity.CENTER
                setShadowLayer(6f, 0f, 2f, Color.BLACK)
                setOnClickListener {
                    val mp = player ?: return@setOnClickListener
                    if (!prepared || !playing || android.os.Build.VERSION.SDK_INT < 23) return@setOnClickListener
                    try {
                        val speed = when (mp.playbackParams.speed) {
                            1f -> 1.5f
                            1.5f -> 2f
                            else -> 1f
                        }
                        mp.playbackParams = mp.playbackParams.setSpeed(speed)
                        text = when (speed) { 1f -> "1×"; 1.5f -> "1,5×"; else -> "2×" }
                        contentDescription = "Скорость воспроизведения $text"
                    } catch (_: IllegalArgumentException) {
                        // Older hardware decoders may reject a particular rate.
                    } catch (_: IllegalStateException) {
                        // The surface closed between the tap and the rate change.
                    }
                }
            }
            overlay.addView(speedButton, FrameLayout.LayoutParams(dp(64f), dp(48f), Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL))
            container = overlay
            texture = surfaceView
            playIcon = icon
            content.addView(overlay, layoutParams(x, y, width, height))
            overlay.animate().alpha(1f).setDuration(120).start()
            // Когда SurfaceTexture будет готов, придёт onSurfaceTextureAvailable →
            // openPlayer(). До этого над пузырём прозрачный оверлей, сквозь
            // который видно превью, поэтому чёрной вспышки нет.
        }

        private fun openPlayer(surfaceTexture: SurfaceTexture) {
            val source = pendingPath ?: return
            if (activeId == null) return
            releasePlayer()
            val media = MediaPlayer()
            try {
                media.setDataSource(source)
                media.setSurface(Surface(surfaceTexture))
                media.isLooping = true
                // Кружок должен заполнять овал, а не лежать в нём с полями.
                media.setVideoScalingMode(MediaPlayer.VIDEO_SCALING_MODE_SCALE_TO_FIT_WITH_CROPPING)
                media.setOnPreparedListener { mp ->
                    if (player !== mp || activeId == null) return@setOnPreparedListener
                    prepared = true
                    try {
                        if (wantPlaying) {
                            mp.start()
                            playing = true
                            applyPlayingVisual(true)
                        } else {
                            playing = false
                            applyPlayingVisual(false)
                        }
                    } catch (e: Exception) {
                        failAndStop()
                    }
                }
                media.setOnCompletionListener { mp ->
                    if (player !== mp || activeId == null) return@setOnCompletionListener
                    // isLooping=true обычно не даёт дойти до completion; страховка.
                    try {
                        mp.seekTo(0)
                        if (wantPlaying) mp.start()
                    } catch (e: Exception) {
                        failAndStop()
                    }
                }
                media.setOnErrorListener { _, _, _ ->
                    failAndStop()
                    true
                }
                player = media
                media.prepareAsync()
            } catch (e: Exception) {
                try { media.release() } catch (ignored: Exception) { }
                failAndStop()
            }
        }

        private fun toggleOnUi() {
            val mp = player
            if (mp == null || !prepared) return
            try {
                if (playing) {
                    mp.pause()
                    playing = false
                    wantPlaying = false
                    applyPlayingVisual(false)
                } else {
                    if (mp.duration > 0 && mp.currentPosition >= mp.duration - 120) mp.seekTo(0)
                    mp.start()
                    playing = true
                    wantPlaying = true
                    applyPlayingVisual(true)
                }
            } catch (e: Exception) {
                failAndStop()
            }
        }

        private fun pauseOnUi() {
            val mp = player ?: return
            if (!prepared) {
                // Подготовка ещё идёт: не начинать воспроизведение, когда окно
                // вернётся. Флаг прочитает onPreparedListener.
                wantPlaying = false
                return
            }
            if (!playing) return
            try {
                mp.pause()
            } catch (e: Exception) {
                // Пауза не удалась — кружок просто останется остановленным.
            }
            playing = false
            wantPlaying = false
            applyPlayingVisual(false)
        }

        private fun applyPlayingVisual(isPlaying: Boolean) {
            playIcon?.visibility = if (isPlaying) View.GONE else View.VISIBLE
            val target = if (isPlaying) playScale else 1f
            texture?.let { view ->
                // Растём вверх от нижней кромки: кружок не должен наезжать на
                // поле ввода, которое живёт под лентой сообщений.
                if (view.height > 0) {
                    view.pivotX = view.width / 2f
                    view.pivotY = view.height.toFloat()
                }
                view.animate()
                    ?.scaleX(target)
                    ?.scaleY(target)
                    ?.setDuration(180)
                    ?.setInterpolator(DecelerateInterpolator())
                    ?.start()
            }
        }

        private fun failAndStop() {
            failedId = activeId
            stopOnUi()
        }

        /** Снять оверлей и освободить плеер. Повторный вызов безопасен. */
        private fun stopOnUi() {
            val old = container
            container = null
            texture = null
            playIcon = null
            pendingPath = null
            prepared = false
            playing = false
            wantPlaying = false
            activeId = null
            releasePlayer()
            if (old != null) {
                (old.parent as? ViewGroup)?.removeView(old)
            }
        }

        private fun releasePlayer() {
            val mp = player
            player = null
            prepared = false
            playing = false
            if (mp != null) {
                try { mp.stop() } catch (ignored: Exception) { }
                try { mp.release() } catch (ignored: Exception) { }
            }
        }

        private fun moveOnUi(x: Float, y: Float, width: Float, height: Float) {
            val overlay = container ?: return
            val params = overlay.layoutParams as? FrameLayout.LayoutParams ?: return
            val left = dp(x)
            val top = dp(y)
            val w = max(1, dp(width))
            val h = max(1, dp(height))
            if (params.leftMargin == left && params.topMargin == top &&
                params.width == w && params.height == h
            ) {
                return
            }
            params.leftMargin = left
            params.topMargin = top
            params.width = w
            params.height = h
            overlay.layoutParams = params
        }

        private fun layoutParams(x: Float, y: Float, width: Float, height: Float): FrameLayout.LayoutParams {
            val params = FrameLayout.LayoutParams(max(1, dp(width)), max(1, dp(height)))
            params.gravity = Gravity.TOP or Gravity.START
            params.leftMargin = dp(x)
            params.topMargin = dp(y)
            return params
        }

        private fun dp(value: Float): Int = (value * density).roundToInt().coerceAtLeast(0)
    }
}

/**
 * Контейнер оверлея. Сообщает наружу о скрытии окна (пауза) и отсоединении
 * (полное освобождение), чтобы плеер не звучал в фоне и не тёк после ухода
 * экрана.
 */
private class InlineOverlayLayout(context: Context) : FrameLayout(context) {
    var onWindowHidden: (() -> Unit)? = null
    var onDetached: (() -> Unit)? = null

    override fun onWindowVisibilityChanged(visibility: Int) {
        super.onWindowVisibilityChanged(visibility)
        if (visibility != View.VISIBLE) onWindowHidden?.invoke()
    }

    override fun onDetachedFromWindow() {
        onDetached?.invoke()
        super.onDetachedFromWindow()
    }
}
