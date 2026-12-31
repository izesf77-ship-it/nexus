package nexus.android

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Outline
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.SurfaceTexture
import android.graphics.drawable.GradientDrawable
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.net.Uri
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.widget.ImageView
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Gravity
import android.view.MotionEvent
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.view.ViewGroup
import android.view.ViewOutlineProvider
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.camera.core.CameraSelector
import androidx.camera.core.MirrorMode
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.video.FallbackStrategy
import androidx.camera.video.FileOutputOptions
import androidx.camera.video.Quality
import androidx.camera.video.QualitySelector
import androidx.camera.video.Recorder
import androidx.camera.video.Recording
import androidx.camera.video.VideoCapture
import androidx.camera.video.VideoRecordEvent
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.effect.Presentation
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.Transformer
import java.io.File
import kotlin.math.min

/**
 * A new Activity would lose the initial finger. Observe the original stream
 * without consuming chat touches and attach the recorder to the same window.
 */
internal class RoundVideoHost(private val activity: AppCompatActivity) {
    private var panel: VideoNotePanel? = null
    private var finger = -1
    private var x = 0f
    private var y = 0f

    fun observe(event: MotionEvent) {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                finger = event.getPointerId(0)
                x = event.rawX
                y = event.rawY
            }
            MotionEvent.ACTION_MOVE -> if (finger == event.getPointerId(0)) {
                panel?.moveHold(event.rawX - x, event.rawY - y)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL, MotionEvent.ACTION_POINTER_UP -> {
                val cancel = event.actionMasked == MotionEvent.ACTION_CANCEL
                if (cancel || finger == event.getPointerId(event.actionIndex)) {
                    finger = -1
                    panel?.releaseHold(cancel)
                }
            }
        }
    }

    fun open(path: String) {
        if (panel != null || !activity.hasWindowFocus() || activity.isFinishing || activity.isDestroyed) {
            MediaBridge.postVideoNote(path, 0.0)
            return
        }
        val overlay = VideoNotePanel(activity, path) { panel = null }
        panel = overlay
        overlay.show(finger >= 0)
    }
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
private class VideoNotePanel(
    private val host: AppCompatActivity,
    private val targetPath: String,
    private val onClose: () -> Unit
) : android.content.ContextWrapper(host), DefaultLifecycleObserver {
    private val isFinishing get() = host.isFinishing || closing
    private val isDestroyed get() = host.isDestroyed
    private val root = FrameLayout(host)
    private var pressed = false
    private var lockPending = false
    private val back = object : androidx.activity.OnBackPressedCallback(true) {
        override fun handleOnBackPressed() = cancelAndClose()
    }

    fun moveHold(dx: Float, dy: Float) {
        if (!pressed || recordingLocked || lockPending || phase == Phase.REVIEW) return
        val action = RecordingGesturePolicy.classify(dx, dy, resources.displayMetrics.density)
        if ((action == RecordingGesturePolicy.Swipe.NONE && !cancelArmed) ||
            (action == RecordingGesturePolicy.Swipe.CANCEL && cancelArmed)) return
        cancelArmed = action == RecordingGesturePolicy.Swipe.CANCEL
        if (action == RecordingGesturePolicy.Swipe.LOCK) {
            lockPending = true
            recordingLocked = true
            recordButton.locked = true
        }
        updateHint()
    }

    fun releaseHold(cancel: Boolean) {
        if (!pressed) return
        pressed = false
        if (cancelArmed || (cancel && !recordingLocked)) {
            cancelAndClose()
        } else if (phase == Phase.RECORDING && !recordingLocked) {
            if (takes.isNotEmpty() || (recordingStarted && segmentNanos >= 500_000_000L)) stopRecording()
            else abortRecording()
        }
    }

    private fun startHeld() {
        if ((!pressed && !lockPending) || !cameraReady || !isResumed || closing) return
        val armed = cancelArmed
        startRecording()
        recordingLocked = lockPending
        recordButton.locked = lockPending
        cancelArmed = armed
        updateHint()
    }

    private enum class Phase { CAMERA, RECORDING, STOPPING, REVIEW, ERROR }

    private lateinit var stage: FrameLayout
    private lateinit var previewView: PreviewView
    private lateinit var reviewTexture: TextureView
    private lateinit var ring: RecordRingView
    private lateinit var timer: CaptureClock
    private lateinit var hint: TextView
    private lateinit var controls: FrameLayout
    private lateinit var recordButton: RecordButtonView
    private lateinit var reviewButtons: LinearLayout
    private lateinit var flipButton: ImageView
    private lateinit var errorPanel: FrameLayout
    private lateinit var errorMessage: TextView
    private lateinit var settingsButton: TextView

    private var provider: ProcessCameraProvider? = null
    private var videoCapture: VideoCapture<Recorder>? = null
    private var recording: Recording? = null
    private var binding = false
    private var cameraReady = false
    private var bindGeneration = 0
    private val takes = mutableListOf<File>()
    private var completedSeconds = 0.0
    private var export: Transformer? = null
    private val destination get() = File(targetPath)
    private var flipReady = false
    private var switching = false
    private var bothLenses = false

    private var phase = Phase.CAMERA
    private var frontCamera = true
    /** Путь из outbox, который выдал Swift. Он же — идентификатор сессии. */

    private var outputFile: File? = null
    private var pendingFile: File? = null
    private var pendingDuration = 0.0
    private var segmentNanos = 0L
    private var recordingLocked = false
    private var cancelArmed = false
    private var abortCurrent = false
    private var recordingStarted = false
    private var recordingStartToken = 0
    private var stopTap = false
    private var touchDownX = 0f
    private var touchDownY = 0f
    private var resultResolved = false
    private var closing = false
    private var isResumed = false
    private var errorAllowsSettings = false

    private var reviewPlayer: MediaPlayer? = null
    private var reviewSurface: Surface? = null
    private var reviewPrepared = false

    private var audioManager: AudioManager? = null
    private var focusRequest: AudioFocusRequest? = null
    private var hasAudioFocus = false

    private val handler = Handler(Looper.getMainLooper())

    private lateinit var changingLens: FrameLayout
    private var transitionId = 0

    // A cold lens may take several seconds to produce its first frame. Keep
    // the last viewfinder frame under a scrim until CameraX reports streaming.
    private fun beginTransition() {
        val still = changingLens.getChildAt(0) as ImageView
        still.scaleX = previewView.scaleX
        still.setImageBitmap(runCatching { previewView.bitmap }.getOrNull())
        changingLens.visibility = View.VISIBLE
        val id = ++transitionId
        handler.postDelayed(object : Runnable {
            override fun run() {
                if (id != transitionId || closing) return
                if (phase == Phase.REVIEW || phase == Phase.ERROR ||
                    (previewView.previewStreamState.value == PreviewView.StreamState.STREAMING &&
                     activeCamera?.cameraInfo?.cameraState?.value?.type == androidx.camera.core.CameraState.Type.OPEN)) {
                    endTransition()
                } else handler.postDelayed(this, 100)
            }
        }, 280)
        handler.postDelayed({
            if (id != transitionId || closing) return@postDelayed
            endTransition()
            // A stale preview state must never stop an active encoder.
            if (phase == Phase.CAMERA) fail("Камера не ответила")
        }, 15_000)
    }

    private fun endTransition() {
        transitionId++
        changingLens.visibility = View.GONE
        (changingLens.getChildAt(0) as ImageView).setImageDrawable(null)
    }

    /**
     * Потеря аудиофокуса (входящий звонок, другое приложение) — запись
     * прекращаем и закрываем экран без результата, чтобы не писать тишину и
     * не держать камеру/микрофон.
     */
    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        if (change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) {
            if (phase == Phase.RECORDING || phase == Phase.STOPPING) {
                cancelAndClose()
            }
        }
    }

    private val permissions =
        host.activityResultRegistry.register("round-video-" + java.util.UUID.randomUUID(), ActivityResultContracts.RequestMultiplePermissions()) { _ ->
            if (hasPermissions()) {
                if (phase == Phase.ERROR) {
                    hideError()
                    presentCamera()
                }
                if (phase == Phase.CAMERA) bindCamera()
            } else {
                showPermissionError()
            }
        }

    fun show(holding: Boolean) {
        pressed = holding && hasPermissions()
        root.keepScreenOn = true
        root.isClickable = true
        audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        buildInterface()
        presentCamera()
        host.onBackPressedDispatcher.addCallback(back)
        host.lifecycle.addObserver(this)
        if (!hasPermissions()) {
            permissions.launch(arrayOf(Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO))
        }
    }

    override fun onResume(owner: LifecycleOwner) {
        isResumed = true
        when (phase) {
            Phase.REVIEW -> {
                playReview()
            }
            Phase.ERROR -> {
                if (errorAllowsSettings && hasPermissions()) {
                    hideError()
                    presentCamera()
                    bindCamera()
                }
            }
            Phase.CAMERA -> {
                if (!cameraReady && !binding && hasPermissions()) bindCamera()
            }
            else -> Unit
        }
    }

    override fun onPause(owner: LifecycleOwner) {
        pressed = false
        lockPending = false
        isResumed = false
        reviewPlayer?.let { player ->
            try { if (player.isPlaying) player.pause() } catch (_: Exception) {}
        }
        if (phase == Phase.RECORDING || phase == Phase.STOPPING) {
            // Сворачивание или входящий звонок: не оставляем камеру и микрофон
            // работать в фоне и не заставляем Swift ждать таймаута опроса.
            cancelAndClose()
        }
    }

    override fun onDestroy(owner: LifecycleOwner) = cancelAndClose()

    private fun finish() {
        closing = true
        previewGeneration++
        handler.removeCallbacksAndMessages(null)
        back.remove()
        permissions.unregister()
        host.lifecycle.removeObserver(this)
        (root.parent as? ViewGroup)?.removeView(root)
        onClose()
    }

    // ------------------------------------------------------------- Интерфейс

    private var activeCamera: androidx.camera.core.Camera? = null
    private var torchOn = false
    private var muted = true
    private var paused = false
    private lateinit var torch: ImageView
    private lateinit var pause: ImageView
    private lateinit var sound: ImageView
    private lateinit var discard: ImageView
    private lateinit var holdRow: LinearLayout
    private lateinit var lock: ImageView
    private lateinit var strip: FrameLayout
    private lateinit var frames: LinearLayout
    private lateinit var cursor: PlaybackHead
    @Volatile private var previewGeneration = 0

    private fun clock(seconds: Double): String {
        val cs = (seconds * 100).toInt()
        return String.format(java.util.Locale.ROOT, "%d:%02d,%02d", cs / 6000, cs / 100 % 60, cs % 100)
    }

    private fun glass(radius: Int = 26) = roundedBackground(0x33FFFFFF, radius).also {
        it.setStroke(dp(1).coerceAtLeast(1), 0x26FFFFFF)
    }

    private fun icon(label: String, path: String, click: () -> Unit) = ImageView(host).apply {
        background = glass()
        contentDescription = label
        setImageDrawable(Glyph(path))
        setPadding(dp(9), dp(9), dp(9), dp(9))
        setOnClickListener { click() }
    }

    private fun buildInterface() {
        val content = host.findViewById<ViewGroup>(android.R.id.content)
        root.setBackgroundColor(0xFF16151F.toInt())
        val chatView = content.getChildAt(0)
        val previous = chatView?.importantForAccessibility
        chatView?.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        root.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
            override fun onViewAttachedToWindow(v: View) {}
            override fun onViewDetachedFromWindow(v: View) {
                if (previous != null) chatView.importantForAccessibility = previous
            }
        })
        // Blur in memory only. Never write chat pixels to the video or disk.
        if (android.os.Build.VERSION.SDK_INT >= 31) {
            val chat = chatView
            chat?.setRenderEffect(android.graphics.RenderEffect.createBlurEffect(
                dp(34).toFloat(), dp(34).toFloat(), android.graphics.Shader.TileMode.CLAMP))
            root.setBackgroundColor(0xA0101018.toInt())
            root.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
                override fun onViewAttachedToWindow(v: View) {}
                override fun onViewDetachedFromWindow(v: View) { chat?.setRenderEffect(null) }
            })
        }
        val area = FrameLayout(host)
        root.addView(area, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        ViewCompat.setOnApplyWindowInsetsListener(root) { _, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            area.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            insets
        }
        stage = FrameLayout(this)
        area.addView(stage, FrameLayout.LayoutParams(1, 1, Gravity.TOP or Gravity.CENTER_HORIZONTAL))
        area.addOnLayoutChangeListener { v, _, _, _, _, _, _, _, _ ->
            val h = v.height - v.paddingTop - v.paddingBottom
            val side = minOf(dp(480), v.width - v.paddingLeft - v.paddingRight - dp(24), h - dp(168)).coerceAtLeast(1)
            val lp = stage.layoutParams as FrameLayout.LayoutParams
            val top = ((h - dp(156) - side) / 2).coerceAtLeast(0)
            if (lp.width != side || lp.topMargin != top) {
                lp.width = side
                lp.height = side
                lp.topMargin = top
                stage.layoutParams = lp
            }
        }
        previewView = PreviewView(this).apply {
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FILL_CENTER
            clipToOutline = true
            outlineProvider = ovalOutline()
        }
        stage.addView(previewView, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ))

        reviewTexture = TextureView(this).apply {
            clipToOutline = true
            outlineProvider = ovalOutline()
            visibility = View.GONE
            surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                override fun onSurfaceTextureAvailable(surface: SurfaceTexture, width: Int, height: Int) {
                    if (phase == Phase.REVIEW) openReviewPlayer()
                }

                override fun onSurfaceTextureSizeChanged(surface: SurfaceTexture, width: Int, height: Int) {
                    if (reviewPrepared) reviewPlayer?.let { fitReview(it.videoWidth, it.videoHeight) }
                }

                override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean {
                    releaseReviewPlayer()
                    return true
                }

                override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit
            }
        }
        stage.addView(reviewTexture, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ))

        changingLens = FrameLayout(host).apply {
            clipToOutline = true
            outlineProvider = ovalOutline()
            setBackgroundColor(0xff171721.toInt())
            visibility = View.GONE
            addView(ImageView(host).apply {
                scaleType = ImageView.ScaleType.CENTER_CROP
                alpha = 0.55f
            }, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
            addView(android.widget.ProgressBar(host).apply {
                indeterminateTintList = android.content.res.ColorStateList.valueOf(Color.WHITE)
                contentDescription = "Переключение камеры"
            }, FrameLayout.LayoutParams(dp(34), dp(34), Gravity.CENTER))
        }
        stage.addView(changingLens, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        ring = RecordRingView(this)
        stage.addView(ring, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ))

        sound = icon("Включить звук", SILENT) {
            muted = !muted
            val volume = if (muted) 0f else 1f
            reviewPlayer?.setVolume(volume, volume)
            sound.setImageDrawable(Glyph(if (muted) SILENT else SOUND))
            sound.contentDescription = if (muted) "Включить звук" else "Выключить звук"
        }
        sound.background = circleBackground(0x80000000.toInt())
        stage.addView(sound, FrameLayout.LayoutParams(dp(40), dp(40), Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply { bottomMargin = dp(8) })

        controls = FrameLayout(host)
        area.addView(controls, FrameLayout.LayoutParams(MATCH_PARENT, dp(153), Gravity.BOTTOM))
        fun place(view: View, right: Boolean, x: Int, bottom: Int, w: Int = 42, h: Int = 42) {
            controls.addView(view, FrameLayout.LayoutParams(dp(w), dp(h),
                Gravity.BOTTOM or (if (right) Gravity.RIGHT else Gravity.LEFT)).apply {
                if (right) rightMargin = dp(x) else leftMargin = dp(x)
                bottomMargin = dp(bottom)
            })
        }
        flipButton = icon("Переключить камеру", FLIP) { flipCamera() }
        place(flipButton, false, 18, 68)
        torch = icon("Вспышка", FLASH_OFF) {
            val camera = activeCamera ?: return@icon
            torchOn = !torchOn
            camera.cameraControl.enableTorch(torchOn)
            torch.setImageDrawable(Glyph(if (torchOn) FLASH else FLASH_OFF))
        }
        place(torch, false, 70, 68)
        pause = icon("Пауза", PAUSE) {
            if (phase != Phase.RECORDING || switching) return@icon
            if (recording == null && paused && takes.isNotEmpty()) {
                paused = false
                startRecording(continuing = true)
                return@icon
            }
            val take = recording ?: return@icon
            if (!recordingStarted) return@icon
            if (!paused) {
                take.pause()
                paused = true
            } else {
                take.resume()
                paused = false
            }
            updateHint()
        }
        place(pause, true, 23, 86)
        lock = icon("Зафиксировать запись", LOCK) {
            recordingLocked = true
            recordButton.locked = true
            updateHint()
        }
        place(lock, true, 23, 84, 42, 64)
        holdRow = LinearLayout(host).apply {
            gravity = Gravity.CENTER_VERTICAL
            background = glass()
            setPadding(dp(12), 0, dp(51), 0)
        }
        controls.addView(holdRow, FrameLayout.LayoutParams(MATCH_PARENT, dp(44), Gravity.BOTTOM).apply {
            setMargins(dp(17), 0, dp(44), dp(14))
        })
        timer = CaptureClock(host)
        holdRow.addView(timer, LinearLayout.LayoutParams(dp(93), MATCH_PARENT))
        hint = TextView(host).apply {
            gravity = Gravity.CENTER
            setTextColor(Color.WHITE)
            textSize = 14f
            setAutoSizeTextTypeUniformWithConfiguration(10,14,1,android.util.TypedValue.COMPLEX_UNIT_SP)
            maxLines = 1
            setOnClickListener { cancelAndClose() }
        }
        holdRow.addView(hint, LinearLayout.LayoutParams(0,MATCH_PARENT,1f))
        recordButton = RecordButtonView(this).apply {
            contentDescription = "Записать видеосообщение"
            setOnTouchListener { _, event -> handleRecordTouch(event) }
        }
        place(recordButton,true,0,0,88,84)
        discard = icon("Отменить", CLOSE) { cancelAndClose() }
        place(discard,false,18,14)

        reviewButtons = LinearLayout(host).apply { gravity = Gravity.CENTER_VERTICAL }
        controls.addView(reviewButtons, FrameLayout.LayoutParams(MATCH_PARENT, dp(46), Gravity.BOTTOM).apply {
            setMargins(dp(18), 0, dp(18), dp(14))
        })
        reviewButtons.addView(icon("Удалить запись",TRASH) { cancelAndClose() }, LinearLayout.LayoutParams(dp(42),dp(42)))
        strip = FrameLayout(host).apply {
            background = glass()
            clipToOutline = true
            contentDescription = "Прокрутить видео"
            setOnTouchListener { view, event ->
                val position = (event.x / view.width.coerceAtLeast(1)).coerceIn(0f,1f)
                if (reviewPrepared) reviewPlayer?.seekTo((position * pendingDuration * 1000).toLong(), MediaPlayer.SEEK_CLOSEST)
                true
            }
        }
        frames = LinearLayout(host)
        strip.addView(frames, FrameLayout.LayoutParams(MATCH_PARENT,MATCH_PARENT))
        cursor = PlaybackHead(host)
        strip.addView(cursor, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        reviewButtons.addView(strip, LinearLayout.LayoutParams(0,dp(39),1f).apply { setMargins(dp(8),0,dp(8),0) })
        reviewButtons.addView(icon("Отправить видеосообщение",SEND) { confirmSend() }.apply {
            background = circleBackground(BLUE)
        },LinearLayout.LayoutParams(dp(44),dp(44)))
        val again = icon("Переснять видео", ROUND) { retake() }
        place(again, true, 19, 70)
        retakeButton = again
        buildErrorPanel(root)
        content.addView(root, ViewGroup.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        ViewCompat.requestApplyInsets(root)
    }

    private lateinit var retakeButton: ImageView

    // A changing TextView requests layout and invalidates the entire
    // accessibility subtree on every tick. Use fixed bounds for this readout.
    private class CaptureClock(context: Context) : View(context) {
        private val density = resources.displayMetrics.density
        private val pen = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            textSize = 14f * density
            typeface = android.graphics.Typeface.MONOSPACE
        }
        var text: String = ""
            set(value) {
                if (field == value) return
                field = value
                invalidate()
            }
        override fun onDraw(canvas: Canvas) {
            val center = height / 2f
            pen.color = 0xFFFF3559.toInt()
            canvas.drawCircle(7f * density, center, 4.5f * density, pen)
            pen.color = Color.WHITE
            canvas.drawText(text, 21f * density, center - (pen.ascent() + pen.descent()) / 2f, pen)
        }
    }

    // Drawing does not move accessibility nodes on every playback tick.
    private class PlaybackHead(context: Context) : View(context) {
        private val pen = Paint().apply { color = Color.WHITE }
        var progress = 0f
            set(value) { field = value; invalidate() }
        override fun onDraw(canvas: Canvas) {
            val stroke = 3 * resources.displayMetrics.density
            val left = (width - stroke) * progress
            canvas.drawRect(left, 0f, left + stroke, height.toFloat(), pen)
        }
    }

    private val cursorTick = object : Runnable {
        override fun run() {
            if (phase != Phase.REVIEW || closing) return
            val player = reviewPlayer
            if (reviewPrepared && player != null && isResumed) {
                cursor.progress = (player.currentPosition.toFloat() /
                    player.duration.coerceAtLeast(1)).coerceIn(0f, 1f)
            }
            handler.postDelayed(this, 80)
        }
    }

    private fun thumbnails(file: File) {
        val generation = ++previewGeneration
        val duration = pendingDuration
        handler.removeCallbacks(cursorTick)
        handler.post(cursorTick)
        frames.removeAllViews()
        Thread({
            val reader = android.media.MediaMetadataRetriever()
            try {
                reader.setDataSource(file.absolutePath)
                for (i in 0..7) {
                    if (generation != previewGeneration) break
                    val frame = reader.getScaledFrameAtTime((duration * 1e6 * i / 8).toLong(),
                        android.media.MediaMetadataRetriever.OPTION_CLOSEST, 120, 120) ?: continue
                    handler.post {
                        if (phase == Phase.REVIEW && generation == previewGeneration && !closing) {
                            frames.addView(ImageView(host).apply {
                                scaleType = ImageView.ScaleType.CENTER_CROP
                                setImageBitmap(frame)
                            }, LinearLayout.LayoutParams(0,MATCH_PARENT,1f))
                        }
                    }
                }
            } catch (_: Exception) {
                // A missing thumbnail must never make the recorded file unusable.
            } finally { runCatching { reader.release() } }
        }, "round-preview").start()
    }
    private fun buildErrorPanel(root: FrameLayout) {
        errorPanel = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
            visibility = View.GONE
        }
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(32), 0, dp(32), 0)
        }
        errorPanel.addView(column, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.CENTER
        ))

        val icon = TextView(this).apply {
            text = "⚠"
            setTextColor(0xCCFFFFFF.toInt())
            textSize = 34f
            gravity = Gravity.CENTER
        }
        column.addView(icon, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ))

        errorMessage = TextView(this).apply {
            setTextColor(0xD9FFFFFF.toInt())
            textSize = 14f
            gravity = Gravity.CENTER
            setPadding(0, dp(14), 0, dp(18))
        }
        column.addView(errorMessage, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ))

        settingsButton = TextView(this).apply {
            text = "Открыть настройки"
            setTextColor(Color.WHITE)
            textSize = 14f
            gravity = Gravity.CENTER
            background = roundedBackground(0x24FFFFFF, 22)
            setPadding(dp(20), dp(11), dp(20), dp(11))
            setOnClickListener { openAppSettings() }
            visibility = View.GONE
        }
        column.addView(settingsButton, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { bottomMargin = dp(10) })

        val closeError = TextView(this).apply {
            text = "Закрыть"
            setTextColor(0xB3FFFFFF.toInt())
            textSize = 14f
            gravity = Gravity.CENTER
            setPadding(dp(20), dp(11), dp(20), dp(11))
            setOnClickListener { cancelAndClose() }
        }
        column.addView(closeError, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ))

        root.addView(errorPanel, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ))
    }

    /** Состояние живой камеры: превью, кнопка записи, подсказка. */
    private fun presentCamera() {
        phase = Phase.CAMERA
        previewGeneration++
        handler.removeCallbacks(cursorTick)
        stage.visibility = View.VISIBLE
        previewView.visibility = View.VISIBLE
        reviewTexture.visibility = View.GONE
        controls.visibility = View.VISIBLE
        hint.visibility = View.VISIBLE
        recordButton.visibility = View.VISIBLE
        recordButton.isRecording = false
        recordButton.locked = false
        recordButton.alpha = if (cameraReady) 1f else 0.45f
        reviewButtons.visibility = View.GONE
        ring.isRecording = false
        ring.progress = 0f
        timer.visibility = View.GONE
        recordingLocked = false
        cancelArmed = false
        stopTap = false
        lockPending = false
        updateHint()
    }

    private fun updateHint() {
        val reviewing = phase == Phase.REVIEW
        val recordingNow = phase == Phase.RECORDING
        val idle = phase == Phase.CAMERA
        fun View.show(visible: Boolean) { visibility = if (visible) View.VISIBLE else View.GONE }
        sound.show(reviewing)
        retakeButton.show(reviewing)
        holdRow.show(!reviewing)
        flipButton.show((idle || recordingNow) && bothLenses)
        flipButton.isEnabled = !switching && cameraReady && (idle || flipReady)
        pause.isEnabled = !switching && (recordingStarted || paused)
        flipButton.alpha = if (flipButton.isEnabled) 1f else 0.45f
        recordButton.contentDescription = if (recordingNow && recordingLocked) "Завершить запись" else "Записать видеосообщение"
        torch.show((idle || recordingNow) && activeCamera?.cameraInfo?.hasFlashUnit() == true)
        if (!torchOn) torch.setImageDrawable(Glyph(FLASH_OFF))
        lock.show(recordingNow && !recordingLocked)
        pause.show(recordingNow && recordingLocked)
        pause.setImageDrawable(Glyph(if (!paused) PAUSE else PLAY))
        pause.contentDescription = if (!paused) "Пауза" else "Продолжить"
        discard.show(idle || export != null)
        holdRow.setPadding(dp(if (idle || export != null) 52 else 10),0,dp(46),0)
        hint.setTextColor(if (cancelArmed) 0xFFFF5268.toInt() else if (recordingLocked) 0xFF78B6FF.toInt() else Color.WHITE)
        hint.isClickable = recordingNow && recordingLocked
        hint.text = when {
            idle -> if (cameraReady) "Удерживайте для записи" else "Запуск камеры…"
            phase == Phase.STOPPING -> "Подготовка…"
            cancelArmed -> "Отпустите для отмены"
            recordingLocked -> "Отмена"
            else -> "‹  Влево — отмена"
        }
    }

    private fun showError(message: String, allowSettings: Boolean) {
        if (isFinishing || isDestroyed) return
        phase = Phase.ERROR
        errorAllowsSettings = allowSettings
        ring.isRecording = false
        recordButton.isRecording = false
        reviewButtons.visibility = View.GONE
        errorMessage.text = message
        settingsButton.visibility = if (allowSettings) View.VISIBLE else View.GONE
        errorPanel.visibility = View.VISIBLE
        previewView.visibility = View.GONE
        reviewTexture.visibility = View.GONE
        controls.visibility = View.GONE
        timer.visibility = View.GONE
        provider?.unbindAll()
        videoCapture = null
        cameraReady = false
    }

    private fun hideError() {
        errorPanel.visibility = View.GONE
        errorAllowsSettings = false
    }

    private fun showPermissionError() {
        showError("Нужны камера и микрофон. Разрешите доступ в настройках.", true)
    }

    private fun openAppSettings() {
        try {
            val intent = Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.fromParts("package", packageName, null)
            )
            startActivity(intent)
        } catch (_: Exception) {
            errorMessage.text = "Разрешите камеру и микрофон в настройках приложения."
        }
    }

    // ---------------------------------------------------------------- Камера

    private fun bindCamera() {
        if (binding || cameraReady || isFinishing || isDestroyed || phase != Phase.CAMERA) return
        binding = true
        bindGeneration += 1
        val generation = bindGeneration
        // CameraX can leave the bind future pending forever when the camera is
        // held by another app or a broken vendor HAL. Do not leave the user on
        // a black screen with no controls: show a real error and let them retry.
        handler.postDelayed({
            if (generation == bindGeneration && binding && !cameraReady &&
                phase == Phase.CAMERA && !isFinishing && !isDestroyed
            ) {
                binding = false
                fail("Камера не ответила. Попробуйте ещё раз.")
            }
        }, 9_000)
        val future = ProcessCameraProvider.getInstance(this)
        future.addListener({
            if (generation != bindGeneration || closing) return@addListener
            binding = false
            if (isFinishing || isDestroyed || phase != Phase.CAMERA) return@addListener
            try {
                val provider = future.get()
                this.provider = provider
                bothLenses = runCatching {
                    provider.hasCamera(CameraSelector.DEFAULT_FRONT_CAMERA) &&
                        provider.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)
                }.getOrDefault(false)
                var ok = bindWith(provider, frontCamera)
                if (!ok && frontCamera) {
                    // Фронтальной камеры может не быть — это не повод закрывать
                    // экран, переключаемся на основную.
                    frontCamera = false
                    ok = bindWith(provider, false)
                }
                if (!ok) {
                    cameraReady = false
                    fail("Камера недоступна")
                    return@addListener
                }
                cameraReady = true
                recordButton.alpha = 1f
                updateHint()
                startHeld()
            } catch (_: Exception) {
                cameraReady = false
                fail("Камера недоступна")
            }
        }, ContextCompat.getMainExecutor(this))
    }

    private fun bindWith(provider: ProcessCameraProvider, front: Boolean): Boolean {
        return try {
            val selector = if (front) CameraSelector.DEFAULT_FRONT_CAMERA else CameraSelector.DEFAULT_BACK_CAMERA
            if (!provider.hasCamera(selector)) return false
            val preview = Preview.Builder().build()
            preview.setSurfaceProvider(previewView.surfaceProvider)
            val capture = VideoCapture.Builder(Recorder.Builder()
                .setQualitySelector(
                    QualitySelector.from(
                        Quality.HD,
                        FallbackStrategy.lowerQualityOrHigherThan(Quality.HD)
                    )
                )
                .build())
                .setMirrorMode(MirrorMode.MIRROR_MODE_OFF)
                .build()
            provider.unbindAll()
            activeCamera = provider.bindToLifecycle(host, selector, preview, capture)
            // PreviewView mirrors the selfie texture internally. Undo it
            // on the view only. VideoCapture already records unmirrored.
            previewView.scaleX = if (front) -1f else 1f
            torchOn = false
            videoCapture = capture
            true
        } catch (_: Exception) {
            videoCapture = null
            false
        }
    }

    private fun flipCamera() {
        val live = phase == Phase.RECORDING && flipReady
        if ((!live && phase != Phase.CAMERA) || switching || !cameraReady || binding || closing) return
        val selector = if (frontCamera) CameraSelector.DEFAULT_BACK_CAMERA else CameraSelector.DEFAULT_FRONT_CAMERA
        if (!runCatching { provider?.hasCamera(selector) == true }.getOrDefault(false)) {
            unavailable()
            return
        }
        if (live) {
            // The original hold may end as the second finger selects a lens.
            // Keep the round recording until an explicit stop or cancellation.
            recordingLocked = true
            recordButton.locked = true
            cancelArmed = false
            stopTap = false
            retryLens = true
        }
        if (torchOn) activeCamera?.cameraControl?.enableTorch(false)
        val active = recording
        if (live && active != null) {
            // Do not unbind a running encoder. A release/cancel during this
            // transition takes precedence over starting another segment.
            switching = true
            updateHint()
            finishSegment(active)
        } else {
            changeInput()
        }
    }

    private fun changeInput(): Boolean {
        val cameras = provider ?: return false
        beginTransition()
        if (bindWith(cameras, !frontCamera)) {
            frontCamera = !frontCamera
        } else if (bindWith(cameras, frontCamera)) {
            unavailable()
        } else {
            cameraReady = false
            if (takes.isEmpty()) fail("Камера недоступна")
            else completeMovie()
            return false
        }
        updateHint()
        return true
    }

    private fun unavailable() {
        android.widget.Toast.makeText(host, "Другая камера недоступна", android.widget.Toast.LENGTH_SHORT).show()
    }

    // --------------------------------------------------------------- Запись

    private fun handleRecordTouch(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                if (phase == Phase.RECORDING) {
                    if (recordingLocked) stopTap = true
                    return true
                }
                if (phase != Phase.CAMERA) return false
                if (!cameraReady) {
                    hint.text = "Камера ещё не готова"
                    hint.setTextColor(0x8CFFFFFF.toInt())
                    return true
                }
                touchDownX = event.rawX
                touchDownY = event.rawY
                stopTap = false
                recordingLocked = false
                cancelArmed = false
                startRecording()
                return true
            }
            MotionEvent.ACTION_MOVE -> {
                if (phase == Phase.RECORDING && !recordingLocked) {
                    val dx = event.rawX - touchDownX
                    val dy = event.rawY - touchDownY
                    when (RecordingGesturePolicy.classify(dx, dy, resources.displayMetrics.density)) {
                        RecordingGesturePolicy.Swipe.LOCK -> {
                            recordingLocked = true
                            cancelArmed = false
                            recordButton.locked = true
                        }
                        RecordingGesturePolicy.Swipe.CANCEL -> {
                            cancelArmed = true
                            recordButton.locked = false
                        }
                        RecordingGesturePolicy.Swipe.NONE -> {
                            cancelArmed = false
                            recordButton.locked = false
                        }
                    }
                    updateHint()
                }
                return true
            }
            MotionEvent.ACTION_UP -> {
                if (phase == Phase.RECORDING) {
                    when {
                        stopTap -> {
                            stopTap = false
                            stopRecording()
                        }
                        recordingLocked -> {
                            // Палец отпущен после фиксации — запись продолжается;
                            // следующий тап по кнопке завершит её.
                            recordButton.locked = true
                        }
                        cancelArmed -> abortRecording()
                        else -> stopRecording()
                    }
                }
                stopTap = false
                return true
            }
            MotionEvent.ACTION_CANCEL -> {
                stopTap = false
                if (phase == Phase.RECORDING && !recordingLocked) abortRecording()
                return true
            }
        }
        return false
    }

    private fun startRecording(continuing: Boolean = false) {
        if (phase != (if (continuing) Phase.RECORDING else Phase.CAMERA)) return
        val capture = videoCapture
        if (capture == null || !cameraReady) {
            hint.text = "Камера ещё не готова"
            hint.setTextColor(0x8CFFFFFF.toInt())
            return
        }
        destination.parentFile?.mkdirs()
        val target = try {
            File.createTempFile("round-part-", ".mp4", destination.parentFile)
        } catch (_: Exception) {
            fail("Не удалось создать файл")
            return
        }
        outputFile = target
        abortCurrent = false
        flipReady = false
        if (!continuing) {
            recordingLocked = false
            cancelArmed = false
            stopTap = false
        }
        segmentNanos = 0L
        recordingStartToken += 1
        val startToken = recordingStartToken
        recordingStarted = false
        paused = false
        val remaining = RecordingGesturePolicy.MAX_SECONDS - completedSeconds
        val options = FileOutputOptions.Builder(target)
            .setDurationLimitMillis((remaining * 1000).toLong().coerceAtLeast(1L)).build()
        try {
            recording = capture.output
                .prepareRecording(this, options)
                .withAudioEnabled()
                .start(ContextCompat.getMainExecutor(this)) { event ->
                    if (startToken == recordingStartToken && !closing) handleVideoEvent(event)
                    else if (event is VideoRecordEvent.Finalize) target.delete()
                }
        } catch (_: SecurityException) {
            fail("Микрофон занят другим приложением")
            return
        } catch (_: Exception) {
            fail("Не удалось начать запись")
            return
        }
        if (!continuing) requestAudioFocus()
        phase = Phase.RECORDING
        ring.progress = RecordingGesturePolicy.progress(completedSeconds)
        ring.isRecording = true
        recordButton.isRecording = true
        recordButton.locked = recordingLocked
        recordButton.alpha = 1f
        timer.visibility = View.VISIBLE
        timer.text = clock(completedSeconds)
        updateHint()
        handler.postDelayed({
            if (phase == Phase.RECORDING && startToken == recordingStartToken && recording != null && !recordingStarted) {
                fail("Запись не началась. Попробуйте ещё раз.")
            }
        }, 8_000)
    }

    private fun stopRecording() = finishTake(discard = false)

    private fun abortRecording() = finishTake(discard = true)

    private fun finishTake(discard: Boolean) {
        if (phase != Phase.RECORDING) return
        val active = recording
        phase = Phase.STOPPING
        abortCurrent = discard
        recordingLocked = false
        cancelArmed = false
        ring.isRecording = false
        recordButton.isRecording = false
        recordButton.locked = false
        recordButton.alpha = 0.45f
        updateHint()
        abandonAudioFocus()
        if (active == null) {
            if (discard) resetToCamera() else completeMovie()
        } else if (!switching) {
            finishSegment(active)
        }
    }

    private fun finishSegment(active: Recording) {
        // Finalize may never arrive on a camera disconnect. Never let a
        // delayed timeout from a previous take close a later recording.
        handler.postDelayed({
            if (!closing && recording === active) {
                fail("Не удалось завершить запись. Откройте камеру ещё раз.")
            }
        }, 8_000)
        stopOffMain(active)
    }

    private fun stopOffMain(active: Recording) {
        Thread({
            try {
                active.stop()
            } catch (_: Exception) {
                handler.post {
                    if (!closing && recording === active) fail("Запись не удалась")
                }
            }
        }, "nexus-video-stop").start()
    }

    private fun handleVideoEvent(event: VideoRecordEvent) {
        if (event is VideoRecordEvent.Start) {
            if (phase != Phase.RECORDING || recordingStarted) return
            recordingStarted = true
            updateHint()
            return
        }
        if (event is VideoRecordEvent.Status && recordingStarted && phase == Phase.RECORDING) {
            // Start acknowledges the recorder, not the first camera frame.
            // Count encoded time only so pauses and lens warmup never add time.
            segmentNanos = event.recordingStats.recordedDurationNanos
            if (segmentNanos > 0 && !switching) {
                retryLens = false
                if (changingLens.visibility == View.VISIBLE) endTransition()
            }
            val elapsed = completedSeconds + segmentNanos / 1_000_000_000.0
            timer.text = clock(elapsed)
            ring.progress = RecordingGesturePolicy.progress(elapsed)
            if (!flipReady && segmentNanos >= 500_000_000L) {
                flipReady = true
                updateHint()
            }
            return
        }
        if (event !is VideoRecordEvent.Finalize) return
        val change = switching && phase == Phase.RECORDING
        switching = false
        recording = null
        recordingStarted = false
        val file = outputFile
        outputFile = null
        if (isFinishing || isDestroyed || closing || abortCurrent) {
            file?.delete()
            if (!closing) resetToCamera()
            return
        }
        val duration = event.recordingStats.recordedDurationNanos / 1_000_000_000.0
        val limit = event.error == VideoRecordEvent.Finalize.ERROR_DURATION_LIMIT_REACHED
        if ((event.hasError() && !limit) || file == null || file.length() == 0L || duration <= 0) {
            file?.delete()
            // Some devices release the previous encoder asynchronously. Retry
            // the new lens once, only while still recording and before frames.
            if (retryLens && !change && !limit && phase == Phase.RECORDING &&
                !paused && takes.isNotEmpty() && segmentNanos == 0L) {
                retryLens = false
                val cameras = provider
                if (cameras != null && bindWith(cameras, frontCamera)) {
                    startRecording(continuing = true)
                    return
                }
            }
            if (takes.isEmpty()) fail("Запись не удалась") else completeMovie()
            return
        }
        takes.add(file)
        completedSeconds += duration
        if (change && !limit && completedSeconds < RecordingGesturePolicy.MAX_SECONDS - 0.5) {
            if (changeInput() && !paused) startRecording(continuing = true)
            return
        }
        completeMovie()
    }

    private var retryLens = false

    private fun clearTakes() {
        retryLens = false
        switching = false
        flipReady = false
        val active = export
        export = null
        if (active != null) {
            runCatching { active.cancel() }
            destination.delete()
        }
        takes.forEach { it.delete() }
        takes.clear()
        completedSeconds = 0.0
    }

    private fun completeMovie() {
        if (closing || export != null) return
        abandonAudioFocus()
        if (!RecordingGesturePolicy.accepted(completedSeconds)) {
            resetToCamera()
            hint.text = "Слишком коротко — удерживайте дольше"
            return
        }
        val target = destination
        target.delete()
        if (takes.size == 1) {
            // The common case is a rename in the same private directory.
            if (!takes.single().renameTo(target)) return fail("Видео не сохранилось")
            ready(target, completedSeconds)
            return
        }
        phase = Phase.STOPPING
        ring.isRecording = false
        recordButton.visibility = View.GONE
        timer.visibility = View.GONE
        provider?.unbindAll()
        cameraReady = false
        videoCapture = null
        try {
            // Media3 decodes the orientation of each camera independently.
            // Center crop only the square that is visible in the round player.
            val square = Presentation.createForWidthAndHeight(720, 720, Presentation.LAYOUT_SCALE_TO_FIT_WITH_CROP)
            val items = takes.map {
                EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(it)))
                    .setEffects(Effects(emptyList(), listOf(square))).build()
            }
            val sequence = EditedMediaItemSequence.Builder(items).build()
            val composition = Composition.Builder(sequence).build()
            val worker = Transformer.Builder(host)
                .setAudioMimeType(MimeTypes.AUDIO_AAC)
                .setVideoMimeType(MimeTypes.VIDEO_H264)
                .addListener(object : Transformer.Listener {
                    override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                        if (closing || export == null) return
                        if (target.length() <= 0 || exportResult.audioMimeType == null ||
                            exportResult.videoMimeType == null) return fail("Не удалось собрать видео со звуком")
                        export = null
                        ready(target, completedSeconds)
                    }
                    override fun onError(composition: Composition, exportResult: ExportResult,
                                         exportException: ExportException) {
                        if (!closing && export != null) fail("Не удалось собрать видеосообщение")
                    }
                }).build()
            export = worker
            updateHint()
            worker.start(composition, target.absolutePath)
            handler.postDelayed({
                if (export === worker && !closing) fail("Подготовка видео заняла слишком много времени")
            }, 90_000)
        } catch (_: Exception) {
            fail("Не удалось подготовить видеосообщение")
        }
    }

    private fun ready(file: File, duration: Double) {
        clearTakes()
        pendingFile = file
        pendingDuration = duration
        showReviewUi()
    }

    // ---------------------------------------------------------- Предпросмотр

    private fun showReviewUi() {
        endTransition()
        phase = Phase.REVIEW
        // Освобождаем камеру и микрофон: пока человек смотрит кружок, они не
        // нужны. На «Переснять» камера поднимется заново.
        provider?.unbindAll()
        videoCapture = null
        cameraReady = false
        abortCurrent = false
        recordingLocked = false
        cancelArmed = false
        stopTap = false
        stage.visibility = View.VISIBLE
        previewView.visibility = View.GONE
        reviewTexture.visibility = View.VISIBLE
        controls.visibility = View.VISIBLE
        hint.visibility = View.VISIBLE
        recordButton.visibility = View.GONE
        recordButton.isRecording = false
        recordButton.locked = false
        recordButton.alpha = 1f
        reviewButtons.visibility = View.VISIBLE
        ring.isRecording = false
        ring.progress = 1f
        timer.visibility = View.VISIBLE
        timer.text = clock(pendingDuration)
        updateHint()
        pendingFile?.let { thumbnails(it) }
        openReviewPlayer()
    }

    // TextureView stretches the entire video to its square bounds by default.
    // Match PreviewView.FILL_CENTER using the player's display dimensions.
    // Positive scales preserve left/right and the original file is untouched.
    private fun fitReview(videoWidth: Int, videoHeight: Int) {
        val width = reviewTexture.width
        val height = reviewTexture.height
        if (width <= 0 || height <= 0 || videoWidth <= 0 || videoHeight <= 0) return
        val ratio = (videoWidth.toFloat() / videoHeight) / (width.toFloat() / height)
        reviewTexture.setTransform(Matrix().apply {
            setScale(maxOf(1f, ratio), maxOf(1f, 1f / ratio), width / 2f, height / 2f)
        })
    }

    private fun openReviewPlayer() {
        if (phase != Phase.REVIEW || reviewPlayer != null) return
        val texture = reviewTexture.surfaceTexture ?: return
        val file = pendingFile ?: return
        releaseReviewPlayer()
        val player = MediaPlayer()
        try {
            player.setDataSource(file.absolutePath)
            val surface = Surface(texture)
            player.setSurface(surface)
            player.isLooping = true
            player.setOnVideoSizeChangedListener { current, width, height ->
                if (current === reviewPlayer) fitReview(width, height)
            }
            player.setOnPreparedListener { prepared ->
                if (prepared !== reviewPlayer) return@setOnPreparedListener
                fitReview(prepared.videoWidth, prepared.videoHeight)
                prepared.setVolume(if (muted) 0f else 1f, if (muted) 0f else 1f)
                reviewPrepared = true
                if (isResumed && phase == Phase.REVIEW) {
                    try { prepared.start() } catch (_: Exception) {}
                }
            }
            player.setOnErrorListener { _, _, _ -> true }
            player.prepareAsync()
            reviewPlayer = player
            reviewSurface = surface
        } catch (_: Exception) {
            try { player.release() } catch (_: Exception) {}
        }
    }

    private fun playReview() {
        if (phase != Phase.REVIEW || !reviewPrepared) return
        try {
            if (reviewPlayer?.isPlaying == false) reviewPlayer?.start()
        } catch (_: Exception) {}
    }

    private fun releaseReviewPlayer() {
        reviewPrepared = false
        val player = reviewPlayer
        reviewPlayer = null
        try { player?.stop() } catch (_: Exception) {}
        try { player?.release() } catch (_: Exception) {}
        val surface = reviewSurface
        reviewSurface = null
        try { surface?.release() } catch (_: Exception) {}
    }

    private fun retake() {
        if (phase != Phase.REVIEW) return
        releaseReviewPlayer()
        pendingFile?.delete()
        pendingFile = null
        pendingDuration = 0.0
        reviewTexture.visibility = View.GONE
        resetToCamera()
    }

    private fun confirmSend() {
        if (phase != Phase.REVIEW) return
        val file = pendingFile
        if (file == null || !file.exists() || file.length() == 0L) {
            fail("Видео не сохранилось")
            return
        }
        if (!RecordingGesturePolicy.accepted(pendingDuration)) {
            file.delete()
            pendingFile = null
            pendingDuration = 0.0
            resetToCamera()
            hint.text = "Слишком коротко — удерживайте дольше"
            hint.setTextColor(0x8CFFFFFF.toInt())
            return
        }
        val duration = min(pendingDuration, RecordingGesturePolicy.MAX_SECONDS)
        // Файл уже в outbox: после postVideoNote им владеет Swift/media outbox.
        pendingFile = null
        pendingDuration = 0.0
        releaseReviewPlayer()
        provider?.unbindAll()
        videoCapture = null
        abandonAudioFocus()
        resultResolved = true
        MediaBridge.postVideoNote(file.absolutePath, duration)
        finish()
    }

    private fun resetToCamera() {
        clearTakes()
        abandonAudioFocus()
        releaseReviewPlayer()
        pendingFile?.delete()
        pendingFile = null
        pendingDuration = 0.0
        outputFile?.delete()
        outputFile = null
        abortCurrent = false
        recording = null
        reviewTexture.visibility = View.GONE
        presentCamera()
        if (!cameraReady) bindCamera()
    }

    // ---------------------------------------------------- Выход и ошибки

    private fun cancelAndClose() {
        if (closing) return
        closing = true
        clearTakes()
        handler.removeCallbacksAndMessages(null)
        if (phase == Phase.RECORDING || phase == Phase.STOPPING) {
            abortCurrent = true
            if (phase == Phase.RECORDING) recording?.let { stopOffMain(it) }
        }
        recording = null
        releaseReviewPlayer()
        outputFile?.delete()
        outputFile = null
        pendingFile?.delete()
        pendingFile = null
        abandonAudioFocus()
        provider?.unbindAll()
        videoCapture = null
        cameraReady = false
        if (!resultResolved) {
            resultResolved = true
            MediaBridge.postVideoNote(targetPath, 0.0)
        }
        finish()
    }

    private fun fail(message: String) {
        if (resultResolved || closing) return
        closing = true
        clearTakes()
        handler.removeCallbacksAndMessages(null)
        if (phase == Phase.RECORDING || phase == Phase.STOPPING) {
            abortCurrent = true
            if (phase == Phase.RECORDING) recording?.let { stopOffMain(it) }
        }
        recording = null
        releaseReviewPlayer()
        outputFile?.delete()
        outputFile = null
        pendingFile?.delete()
        pendingFile = null
        abandonAudioFocus()
        provider?.unbindAll()
        videoCapture = null
        cameraReady = false
        resultResolved = true
        MediaBridge.postVideoError(message)
        finish()
    }

    // ----------------------------------------------------------- Аудиофокус

    private fun requestAudioFocus() {
        val manager = audioManager ?: return
        try {
            val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                .setOnAudioFocusChangeListener(focusListener, handler)
                .setWillPauseWhenDucked(false)
                .build()
            focusRequest = request
            hasAudioFocus = manager.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        } catch (_: Exception) {
            hasAudioFocus = false
        }
    }

    private fun abandonAudioFocus() {
        val manager = audioManager
        val request = focusRequest
        focusRequest = null
        if (hasAudioFocus && manager != null && request != null) {
            try { manager.abandonAudioFocusRequest(request) } catch (_: Exception) {}
        }
        hasAudioFocus = false
    }

    // -------------------------------------------------------------- Мелочи

    private fun hasPermissions(): Boolean {
        val camera = ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA)
        val microphone = ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO)
        return camera == PackageManager.PERMISSION_GRANTED && microphone == PackageManager.PERMISSION_GRANTED
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    private fun circleBackground(color: Int): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(color)
        }

    private fun roundedBackground(color: Int, radius: Int): GradientDrawable =
        GradientDrawable().apply {
            cornerRadius = dp(radius).toFloat()
            setColor(color)
        }

    private fun ovalOutline(): ViewOutlineProvider = object : ViewOutlineProvider() {
        override fun getOutline(view: View, outline: Outline) {
            outline.setOval(0, 0, view.width, view.height)
        }
    }

    private class RecordRingView(context: android.content.Context) : View(context) {
        var progress = 0f
            set(value) {
                field = value
                invalidate()
            }
        var isRecording = false
            set(value) {
                field = value
                invalidate()
            }

        private val stroke = 3f * resources.displayMetrics.density
        private val track = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = stroke
            color = 0x33FFFFFF
        }
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = stroke
            strokeCap = Paint.Cap.ROUND
            color = Color.WHITE
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            if (!isRecording) return
            val inset = stroke * 1.5f
            val box = RectF(inset, inset, width - inset, height - inset)

            canvas.drawArc(box, -90f, 360f * progress.coerceIn(0f, 1f), false, paint)
        }
    }

    private companion object {
        const val BLUE = -12945185
        const val ROUND = "M8 3H16Q21 3 21 8V16Q21 21 16 21H8Q3 21 3 16V8Q3 3 8 3Z M7 12A5 5 0 1 0 17 12A5 5 0 1 0 7 12"
        const val SEND = "M3 11L21 3L15 21L11 14L3 11Z M11 14L21 3"
        const val UP = "M12 20V4M5 11L12 4L19 11"
        const val FLIP = "M3 7H6L8 4H16L18 7H21V20H3Z M8 13A4 4 0 0 1 15 10L16 11M16 8V11H13M16 14A4 4 0 0 1 9 16L8 15M8 18V15H11"
        const val FLASH = "M14 2L5 13H11L10 22L20 10H13Z"
        const val FLASH_OFF = "M3 3L21 21M10 7L14 2L13 10H20L17 14M13 18L10 22L11 13H5L7 10"
        const val PAUSE = "M8 5V19M16 5V19"
        const val PLAY = "M6 4L20 12L6 20Z"
        const val TRASH = "M3 6H21M9 6V3H15V6M6 6L7 21H17L18 6M10 10V17M14 10V17"
        const val CLOSE = "M5 5L19 19M19 5L5 19"
        const val SPEAKER = "M3 9H6L12 4V20L6 15H3Z"
        const val SILENT = SPEAKER + "M16 10L21 15M21 10L16 15"
        const val SOUND = SPEAKER + "M16 8Q20 12 16 16M19 5Q25 12 19 19"
        const val LOCK = "M6 12H18V22H6ZM9 12V8A3 3 0 0 1 15 8V12M8 4L12 1L16 4"
    }

    private class Glyph(val data: String) : android.graphics.drawable.Drawable() {
        private val path = androidx.core.graphics.PathParser.createPathFromPathData(data)
        private val pen = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.STROKE
            strokeWidth = if (data == PAUSE) 4f else 1.7f
            strokeJoin = Paint.Join.ROUND
            strokeCap = Paint.Cap.ROUND
        }
        override fun draw(canvas: Canvas) {
            val side = min(bounds.width(), bounds.height()).toFloat()
            canvas.save()
            canvas.translate(bounds.exactCenterX()-side/2,bounds.exactCenterY()-side/2)
            canvas.scale(side / 24, side / 24)
            path?.let { canvas.drawPath(it,pen) }
            canvas.restore()
        }
        override fun setAlpha(alpha: Int) { pen.alpha = alpha }
        override fun setColorFilter(filter: android.graphics.ColorFilter?) { pen.colorFilter = filter }
        @Deprecated("Deprecated in Android")
        override fun getOpacity() = android.graphics.PixelFormat.TRANSLUCENT
    }

    private class RecordButtonView(context: Context) : View(context) {
        var isRecording = false
            set(value) { field = value; invalidate() }
        var locked = false
            set(value) { field = value; invalidate() }
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val camera = Glyph(ROUND)
        private val arrow = Glyph(UP)
        override fun onDraw(canvas: Canvas) {
            val cx = width/2f
            val cy = height/2f
            val r = min(cx,cy)
            paint.color = 0x423381EF
            canvas.drawCircle(cx,cy,r,paint)
            paint.color = 0x563381EF
            canvas.drawCircle(cx,cy,r*.88f,paint)
            paint.color = BLUE
            canvas.drawCircle(cx,cy,r*.76f,paint)
            val d = r * .34f
            val glyph = if (locked) arrow else camera
            glyph.setBounds((cx-d).toInt(),(cy-d).toInt(),(cx+d).toInt(),(cy+d).toInt())
            glyph.draw(canvas)
        }
    }
}
