package nexus.android

import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Outline
import android.graphics.SurfaceTexture
import android.graphics.drawable.ColorDrawable
import android.media.MediaPlayer
import android.media.AudioAttributes
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.view.ViewGroup
import android.view.ViewOutlineProvider
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import java.util.Locale
import java.io.File
import android.widget.Toast
import kotlin.math.max
import kotlin.math.min

/**
 * Просмотр видео и кружков. SkipUI не умеет VideoPlayer, поэтому плеер живёт
 * в отдельной Activity: TextureView (его, в отличие от SurfaceView, можно
 * обрезать овалом), MediaPlayer и тонкая полоса прогресса.
 *
 * Кружок играет по кругу и без хрома, обычное видео — с паузой и таймлайном.
 */
class VideoNotePlayerActivity : AppCompatActivity() {

    private lateinit var stage: FrameLayout
    private lateinit var texture: TextureView
    private lateinit var playIcon: TextView
    private lateinit var progress: ProgressBar
    private lateinit var time: TextView
    private lateinit var controls: LinearLayout

    private var player: MediaPlayer? = null
    private var path: String? = null
    private var round = true
    private var prepared = false
    private var foreground = false
    private var wasPlaying = false

    private val handler = Handler(Looper.getMainLooper())
    private val ticker = object : Runnable {
        override fun run() {
            val current = player ?: return
            val duration = max(current.duration, 1)
            val position = current.currentPosition.coerceIn(0, duration)
            progress.progress = (1000L * position / duration).toInt()
            time.text = "${clock(position)} / ${clock(duration)}"
            if (prepared) handler.postDelayed(this, 200)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        path = intent.getStringExtra("path")
        round = intent.getBooleanExtra("round", true)
        if (path.isNullOrEmpty()) {
            finish()
            return
        }
        window.setBackgroundDrawable(ColorDrawable(Color.BLACK))
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        buildInterface()
    }

    override fun onPause() {
        foreground = false
        super.onPause()
        if (!prepared) return
        if (!::playIcon.isInitialized) return
        val current = player ?: return
        wasPlaying = current.isPlaying
        if (wasPlaying) current.pause()
        playIcon.visibility = View.VISIBLE
    }

    override fun onResume() {
        super.onResume()
        foreground = true
        if (!::playIcon.isInitialized) return
        if (wasPlaying && prepared) {
            player?.start()
            playIcon.visibility = View.GONE
        }
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        player?.release()
        player = null
        super.onDestroy()
    }

    // MARK: - Интерфейс

    private fun buildInterface() {
        val root = FrameLayout(this)
        root.setBackgroundColor(Color.BLACK)

        stage = FrameLayout(this)
        root.addView(stage, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ))

        texture = TextureView(this).apply {
            clipToOutline = true
            outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) {
                    if (round) {
                        outline.setOval(0, 0, view.width, view.height)
                    } else {
                        val radius = 14f * resources.displayMetrics.density
                        outline.setRoundRect(0, 0, view.width, view.height, radius)
                    }
                }
            }
            surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                override fun onSurfaceTextureAvailable(surface: SurfaceTexture, width: Int, height: Int) {
                    openPlayer(surface)
                }

                override fun onSurfaceTextureSizeChanged(surface: SurfaceTexture, width: Int, height: Int) = Unit

                override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean {
                    player?.release()
                    player = null
                    return true
                }

                override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit
            }
            setOnClickListener { toggle() }
        }
        val side = min(
            resources.displayMetrics.widthPixels - dp(32),
            (resources.displayMetrics.heightPixels * 0.66).toInt()
        )
        val initial = if (round) side else (side * 0.75).toInt()
        stage.addView(texture, FrameLayout.LayoutParams(initial, initial, Gravity.CENTER))

        playIcon = TextView(this).apply {
            text = "▶"
            setTextColor(Color.WHITE)
            textSize = 40f
            gravity = Gravity.CENTER
            setShadowLayer(8f, 0f, 2f, 0x99000000.toInt())
            visibility = View.GONE
            setOnClickListener { toggle() }
        }
        stage.addView(playIcon, FrameLayout.LayoutParams(dp(72), dp(72), Gravity.CENTER))

        val close = TextView(this).apply {
            text = "✕"
            setTextColor(Color.WHITE)
            textSize = 18f
            gravity = Gravity.CENTER
            background = roundedBackground(0x33000000, 20)
            contentDescription = "Закрыть"
            setOnClickListener { finish() }
        }
        root.addView(close, FrameLayout.LayoutParams(dp(40), dp(40), Gravity.TOP or Gravity.START).apply {
            topMargin = dp(20)
            leftMargin = dp(16)
        })

        // Remote feed previews never pass through the private chat export path.
        path?.let { File(it) }?.takeIf { it.isAbsolute && it.isFile && !it.name.startsWith("nx-feed-") }?.let { file ->
            val actions = LinearLayout(this).apply {
                gravity = Gravity.CENTER
                background = roundedBackground(0x66000000, 22)
            }
            for (save in listOf(true, false)) {
                val action = TextView(this).apply {
                    text = if (save) "Сохранить" else "Поделиться"
                    textSize = 14f
                    setTextColor(Color.WHITE)
                    setPadding(dp(12), 0, dp(12), 0)
                    gravity = Gravity.CENTER
                    setOnClickListener {
                        if (actions.alpha < 1f) return@setOnClickListener
                        actions.alpha = 0.5f
                        Thread {
                            val result = runCatching { MediaExport.video(applicationContext, file, save) }.getOrDefault("failed")
                            runOnUiThread {
                                if (isDestroyed || isFinishing) return@runOnUiThread
                                actions.alpha = 1f
                                val message = when (result) {
                                    "saved" -> "Видео сохранено в галерею"
                                    "started" -> return@runOnUiThread
                                    else -> if (save) "Не удалось сохранить видео" else "Не удалось поделиться видео"
                                }
                                Toast.makeText(applicationContext, message, Toast.LENGTH_SHORT).show()
                            }
                        }.start()
                    }
                }
                actions.addView(action, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(44)))
            }
            root.addView(actions, FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP or Gravity.END
            ).apply {
                topMargin = dp(18)
                rightMargin = dp(16)
            })
        }

        controls = LinearLayout(this)
        controls.orientation = LinearLayout.VERTICAL
        controls.gravity = Gravity.CENTER_HORIZONTAL
        controls.setPadding(dp(20), 0, dp(20), dp(28))
        root.addView(controls, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.BOTTOM
        ))

        progress = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 1000
            progressTintList = ColorStateList.valueOf(Color.WHITE)
            progressBackgroundTintList = ColorStateList.valueOf(0x33FFFFFF)
        }
        controls.addView(progress, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            dp(3)
        ))

        time = TextView(this).apply {
            setTextColor(0xB3FFFFFF.toInt())
            textSize = 11f
            gravity = Gravity.CENTER
            setPadding(0, dp(8), 0, 0)
        }
        controls.addView(time, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ))

        if (round) controls.visibility = View.GONE

        setContentView(root)
    }

    // MARK: - Плеер

    private fun openPlayer(surfaceTexture: SurfaceTexture) {
        val source = path ?: return
        val media = MediaPlayer()
        try {
            if (!round) {
                media.setAudioAttributes(AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
                media.setVolume(1f, 1f)
            }
            media.setDataSource(source)
            media.setSurface(Surface(surfaceTexture))
            media.isLooping = round
            media.setOnPreparedListener {
                prepared = true
                if (!round) layoutForVideo(it.videoWidth, it.videoHeight)
                if (foreground) {
                    it.start()
                    playIcon.visibility = View.GONE
                } else {
                    wasPlaying = true
                }
                handler.post(ticker)
            }
            media.setOnCompletionListener {
                playIcon.visibility = View.VISIBLE
                progress.progress = 1000
            }
            media.setOnErrorListener { _, _, _ ->
                finish()
                true
            }
            media.prepareAsync()
            player = media
        } catch (error: Exception) {
            media.release()
            finish()
        }
    }

    private fun layoutForVideo(width: Int, height: Int) {
        if (width <= 0 || height <= 0) return
        val maxWidth = resources.displayMetrics.widthPixels - dp(32)
        val maxHeight = (resources.displayMetrics.heightPixels * 0.66).toInt()
        val scale = min(maxWidth.toFloat() / width, maxHeight.toFloat() / height)
        val targetWidth = (width * scale).toInt().coerceAtLeast(dp(160))
        val targetHeight = (height * scale).toInt().coerceAtLeast(dp(120))
        texture.layoutParams = FrameLayout.LayoutParams(targetWidth, targetHeight, Gravity.CENTER)
        texture.requestLayout()
    }

    private fun toggle() {
        val current = player ?: return
        if (!prepared) return
        if (current.isPlaying) {
            current.pause()
            playIcon.visibility = View.VISIBLE
        } else {
            if (current.currentPosition >= current.duration - 100) current.seekTo(0)
            current.start()
            playIcon.visibility = View.GONE
            handler.post(ticker)
        }
    }

    // MARK: - Мелочи

    private fun clock(milliseconds: Int): String {
        val total = max(0, milliseconds / 1000)
        return String.format(Locale.US, "%d:%02d", total / 60, total % 60)
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    private fun roundedBackground(color: Int, radius: Int) =
        android.graphics.drawable.GradientDrawable().apply {
            shape = android.graphics.drawable.GradientDrawable.RECTANGLE
            cornerRadius = dp(radius).toFloat()
            setColor(color)
        }
}
