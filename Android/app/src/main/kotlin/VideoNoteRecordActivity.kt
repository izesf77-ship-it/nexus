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
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.net.Uri
import android.os.Bundle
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
import android.view.WindowManager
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
import java.io.File
import kotlin.math.min

/**
 * Кружок: большой круглый предпросмотр камеры, удержание, фиксация, отмена
 * и обязательный предпросмотр записи перед отправкой.
 *
 * Отдельная Activity, а не SwiftUI-экран: Skip Fuse не умеет встраивать
 * TextureView/камеру в иерархию SwiftUI, а без живой картинки запись
 * превращается в кнопку «снимите видео в другом приложении». CameraX берёт на
 * себя ориентацию, выбор размера и кодирование H.264/AAC в mp4.
 *
 * Результат уходит в MediaBridge только после явного «Отправить»:
 *  - `videoNote(path, duration)` — файл в outbox готов к отправке;
 *  - `videoNote(path, 0.0)` с тем же путём — экран закрыт/отменён, Swift
 *    прекращает опрос молча (файла нет, пузырь не создаётся);
 *  - `videoError(message)` — реальная ошибка камеры/записи.
 *
 * Камера и микрофон освобождаются при уходе в фон (onPause), при
 * прерывании аудиофокуса и на время предпросмотра (там работает MediaPlayer).
 */
class VideoNoteRecordActivity : AppCompatActivity() {

    private enum class Phase { CAMERA, RECORDING, STOPPING, REVIEW, ERROR }

    private lateinit var header: LinearLayout
    private lateinit var stage: FrameLayout
    private lateinit var previewView: PreviewView
    private lateinit var reviewTexture: TextureView
    private lateinit var ring: RecordRingView
    private lateinit var timer: TextView
    private lateinit var hint: TextView
    private lateinit var controls: LinearLayout
    private lateinit var recordButton: RecordButtonView
    private lateinit var reviewButtons: LinearLayout
    private lateinit var flipButton: TextView
    private lateinit var errorPanel: FrameLayout
    private lateinit var errorMessage: TextView
    private lateinit var settingsButton: TextView

    private var provider: ProcessCameraProvider? = null
    private var videoCapture: VideoCapture<Recorder>? = null
    private var recording: Recording? = null
    private var binding = false
    private var cameraReady = false
    private var bindGeneration = 0

    private var phase = Phase.CAMERA
    private var frontCamera = true
    /** Путь из outbox, который выдал Swift. Он же — идентификатор сессии. */
    private var targetPath: String = ""
    private var outputFile: File? = null
    private var pendingFile: File? = null
    private var pendingDuration = 0.0
    private var startedAt = 0L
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

    private val ticker = object : Runnable {
        override fun run() {
            if (phase != Phase.RECORDING) return
            val elapsed = (android.os.SystemClock.elapsedRealtime() - startedAt) / 1000.0
            timer.text = RecordingGesturePolicy.clock(elapsed)
            ring.progress = RecordingGesturePolicy.progress(elapsed)
            if (elapsed >= RecordingGesturePolicy.MAX_SECONDS) {
                stopRecording()
                return
            }
            handler.postDelayed(this, 100)
        }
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
        registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { _ ->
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

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val requested = intent.getStringExtra("path")?.takeIf { it.isNotBlank() }
        targetPath = requested ?: File(cacheDir, "video-note-${System.currentTimeMillis()}.mp4").absolutePath
        if (savedInstanceState != null) {
            // Activity пересоздали во время записи: файл/предпросмотр потеряны.
            // Честно закрываемся и снимаем ожидание в Swift.
            resultResolved = true
            MediaBridge.postVideoNote(targetPath, 0.0)
            finish()
            return
        }
        window.setBackgroundDrawable(ColorDrawable(Color.BLACK))
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        buildInterface()
        presentCamera()
        if (hasPermissions()) {
            bindCamera()
        } else {
            permissions.launch(arrayOf(Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO))
        }
    }

    override fun onResume() {
        super.onResume()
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

    override fun onPause() {
        isResumed = false
        reviewPlayer?.let { player ->
            try { if (player.isPlaying) player.pause() } catch (_: Exception) {}
        }
        if (phase == Phase.RECORDING || phase == Phase.STOPPING) {
            // Сворачивание или входящий звонок: не оставляем камеру и микрофон
            // работать в фоне и не заставляем Swift ждать таймаута опроса.
            cancelAndClose()
        }
        super.onPause()
    }

    override fun onDestroy() {
        isResumed = false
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
        if (!resultResolved) {
            resultResolved = true
            if (targetPath.isNotEmpty()) MediaBridge.postVideoNote(targetPath, 0.0)
        }
        abandonAudioFocus()
        provider?.unbindAll()
        videoCapture = null
        super.onDestroy()
    }

    /**
     * Единая точка выхода без результата. Перехватываем finish(), чтобы даже
     * системная кнопка «Назад» сняла ожидание в Swift и не оставила опрос
     * висеть до таймаута. Отмена передаётся тем же путём с duration=0.0:
     * Swift отличает её по пути файла и не показывает ошибку.
     */
    override fun finish() {
        if (!resultResolved) {
            resultResolved = true
            if (targetPath.isNotEmpty()) MediaBridge.postVideoNote(targetPath, 0.0)
        }
        super.finish()
    }

    // ------------------------------------------------------------- Интерфейс

    private fun buildInterface() {
        val root = FrameLayout(this)
        root.setBackgroundColor(Color.BLACK)

        header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(18), dp(14), dp(18), 0)
        }
        root.addView(header, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.TOP
        ))

        val close = TextView(this).apply {
            text = "✕"
            setTextColor(Color.WHITE)
            textSize = 18f
            gravity = Gravity.CENTER
            background = circleBackground(0x1FFFFFFF)
            contentDescription = "Закрыть"
            setOnClickListener { cancelAndClose() }
        }
        header.addView(close, LinearLayout.LayoutParams(dp(40), dp(40)))

        val title = TextView(this).apply {
            text = "Видеосообщение"
            setTextColor(Color.WHITE)
            textSize = 16f
            gravity = Gravity.CENTER
        }
        header.addView(title, LinearLayout.LayoutParams(0, dp(40), 1f))

        flipButton = TextView(this).apply {
            text = "⟲"
            setTextColor(Color.WHITE)
            textSize = 20f
            gravity = Gravity.CENTER
            background = circleBackground(0x1FFFFFFF)
            contentDescription = "Переключить камеру"
            setOnClickListener { flipCamera() }
        }
        header.addView(flipButton, LinearLayout.LayoutParams(dp(40), dp(40)))

        val metrics = resources.displayMetrics
        val side = min(
            metrics.widthPixels - dp(40),
            min((metrics.heightPixels * 0.52f).toInt(), dp(420))
        )

        stage = FrameLayout(this)
        root.addView(stage, FrameLayout.LayoutParams(side, side, Gravity.CENTER))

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

        ring = RecordRingView(this)
        stage.addView(ring, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ))

        timer = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 13f
            gravity = Gravity.CENTER
            background = roundedBackground(0x66000000, 20)
            setPadding(dp(10), dp(4), dp(10), dp(4))
            visibility = View.GONE
        }
        stage.addView(timer, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
        ).apply { bottomMargin = dp(26) })

        controls = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(0, 0, 0, dp(28))
        }
        root.addView(controls, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.BOTTOM
        ))

        hint = TextView(this).apply {
            text = "Загрузка камеры…"
            setTextColor(0x8CFFFFFF.toInt())
            textSize = 12f
            gravity = Gravity.CENTER
            setPadding(dp(16), 0, dp(16), 0)
        }
        controls.addView(hint, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { bottomMargin = dp(16) })

        recordButton = RecordButtonView(this).apply {
            contentDescription = "Записать видеосообщение"
            setOnTouchListener { _, event -> handleRecordTouch(event) }
        }
        controls.addView(recordButton, LinearLayout.LayoutParams(dp(84), dp(84)))

        reviewButtons = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            visibility = View.GONE
        }

        val reshot = TextView(this).apply {
            text = "Переснять"
            setTextColor(Color.WHITE)
            textSize = 15f
            gravity = Gravity.CENTER
            background = roundedBackground(0x24FFFFFF, 24)
            setPadding(dp(22), dp(12), dp(22), dp(12))
            contentDescription = "Переснять видео"
            setOnClickListener { retake() }
        }
        reviewButtons.addView(reshot, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { rightMargin = dp(12) })

        val send = TextView(this).apply {
            text = "Отправить"
            setTextColor(Color.WHITE)
            textSize = 15f
            gravity = Gravity.CENTER
            background = roundedBackground(0xFF4F46E5.toInt(), 24)
            setPadding(dp(26), dp(12), dp(26), dp(12))
            contentDescription = "Отправить видеосообщение"
            setOnClickListener { confirmSend() }
        }
        reviewButtons.addView(send, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ))
        controls.addView(reviewButtons, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ))

        buildErrorPanel(root)
        setContentView(root)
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
        handler.removeCallbacks(ticker)
        phase = Phase.CAMERA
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
        flipButton.alpha = 1f
        flipButton.isEnabled = true
        recordingLocked = false
        cancelArmed = false
        stopTap = false
        updateHint()
    }

    private fun updateHint() {
        val normal = 0x8CFFFFFF.toInt()
        val danger = 0xFFFF6B6B.toInt()
        when (phase) {
            Phase.CAMERA -> {
                hint.visibility = View.VISIBLE
                hint.text = if (cameraReady) "Удерживайте · вверх — фиксация · влево — отмена" else "Загрузка камеры…"
                hint.setTextColor(normal)
            }
            Phase.RECORDING -> {
                hint.visibility = View.VISIBLE
                when {
                    cancelArmed -> {
                        hint.text = "Отпустите, чтобы отменить"
                        hint.setTextColor(danger)
                    }
                    recordingLocked -> {
                        hint.text = "Зафиксировано · нажмите, чтобы завершить"
                        hint.setTextColor(normal)
                    }
                    else -> {
                        hint.text = "Отпустите — предпросмотр · вверх — фиксация"
                        hint.setTextColor(normal)
                    }
                }
            }
            Phase.STOPPING -> {
                hint.visibility = View.VISIBLE
                hint.text = if (abortCurrent) "Отмена…" else "Готовим предпросмотр…"
                hint.setTextColor(normal)
            }
            Phase.REVIEW -> {
                hint.visibility = View.VISIBLE
                hint.text = "Проверьте кружок перед отправкой"
                hint.setTextColor(normal)
            }
            Phase.ERROR -> hint.visibility = View.GONE
        }
    }

    private fun showError(message: String, allowSettings: Boolean) {
        if (isFinishing || isDestroyed) return
        phase = Phase.ERROR
        errorAllowsSettings = allowSettings
        handler.removeCallbacks(ticker)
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
            val recorder = Recorder.Builder()
                .setQualitySelector(
                    QualitySelector.from(
                        Quality.HD,
                        FallbackStrategy.lowerQualityOrHigherThan(Quality.HD)
                    )
                )
                .build()
            val capture = VideoCapture.Builder(recorder)
                .setMirrorMode(MirrorMode.MIRROR_MODE_OFF)
                .build()
            provider.unbindAll()
            provider.bindToLifecycle(this, selector, preview, capture)
            // CameraX 1.4 mirrors front Preview by default, independently of
            // VideoCapture. Undo it only on the live COMPATIBLE preview. Use an
            // absolute value so a rebind or failed flip never toggles twice.
            previewView.scaleX = if (front) -1f else 1f
            videoCapture = capture
            true
        } catch (_: Exception) {
            videoCapture = null
            false
        }
    }

    private fun flipCamera() {
        if (phase != Phase.CAMERA || !cameraReady || binding) return
        val provider = provider ?: return
        val targetFront = !frontCamera
        val selector = if (targetFront) CameraSelector.DEFAULT_FRONT_CAMERA else CameraSelector.DEFAULT_BACK_CAMERA
        val available = try { provider.hasCamera(selector) } catch (_: Exception) { false }
        if (!available) {
            hint.text = "Другая камера недоступна"
            hint.setTextColor(0x8CFFFFFF.toInt())
            return
        }
        frontCamera = targetFront
        cameraReady = false
        recordButton.alpha = 0.45f
        if (!bindWith(provider, targetFront)) {
            // Откат: неудачный flip не должен оставить экран без картинки.
            frontCamera = !targetFront
            if (!bindWith(provider, !targetFront)) {
                fail("Камера недоступна")
                return
            }
        }
        cameraReady = true
        recordButton.alpha = 1f
        updateHint()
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

    private fun startRecording() {
        if (phase != Phase.CAMERA) return
        val capture = videoCapture
        if (capture == null || !cameraReady) {
            hint.text = "Камера ещё не готова"
            hint.setTextColor(0x8CFFFFFF.toInt())
            return
        }
        val target = File(targetPath.ifEmpty { File(cacheDir, "video-note-${System.currentTimeMillis()}.mp4").absolutePath })
        // outbox-каталог мог быть вычищен/не создан — создаём и убираем
        // возможный обрезанный остаток от прошлой попытки.
        target.parentFile?.mkdirs()
        target.delete()
        outputFile = target
        abortCurrent = false
        recordingLocked = false
        cancelArmed = false
        stopTap = false
        recordingStartToken += 1
        val startToken = recordingStartToken
        recordingStarted = false
        val options = FileOutputOptions.Builder(target).build()
        try {
            recording = capture.output
                .prepareRecording(this, options)
                .withAudioEnabled()
                .start(ContextCompat.getMainExecutor(this)) { event ->
                    if (startToken == recordingStartToken && !closing) handleVideoEvent(event)
                }
        } catch (_: SecurityException) {
            outputFile = null
            fail("Микрофон занят другим приложением")
            return
        } catch (_: Exception) {
            outputFile = null
            fail("Не удалось начать запись")
            return
        }
        requestAudioFocus()
        phase = Phase.RECORDING
        ring.progress = 0f
        ring.isRecording = true
        recordButton.isRecording = true
        recordButton.locked = false
        recordButton.alpha = 1f
        timer.visibility = View.VISIBLE
        timer.text = "0:00"
        flipButton.alpha = 0.35f
        flipButton.isEnabled = false
        updateHint()
        handler.postDelayed({
            if (phase == Phase.RECORDING && startToken == recordingStartToken && !recordingStarted) {
                fail("Запись не началась. Попробуйте ещё раз.")
            }
        }, 8_000)
    }

    private fun stopRecording() = finishTake(discard = false)

    private fun abortRecording() = finishTake(discard = true)

    private fun finishTake(discard: Boolean) {
        if (phase != Phase.RECORDING) return
        val active = recording ?: return fail("Запись не началась")
        phase = Phase.STOPPING
        abortCurrent = discard
        recordingLocked = false
        cancelArmed = false
        handler.removeCallbacks(ticker)
        ring.isRecording = false
        recordButton.isRecording = false
        recordButton.locked = false
        recordButton.alpha = 0.45f
        updateHint()
        abandonAudioFocus()
        // Finalize may never arrive on a camera disconnect. Never let a
        // delayed timeout from a previous take close a later recording.
        handler.postDelayed({
            if (!closing && phase == Phase.STOPPING && recording === active) {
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
            startedAt = android.os.SystemClock.elapsedRealtime()
            handler.post(ticker)
            recordingStarted = true
            return
        }
        if (event !is VideoRecordEvent.Finalize) return
        handler.removeCallbacks(ticker)
        recording = null
        abandonAudioFocus()
        val file = outputFile
        outputFile = null
        if (isFinishing || isDestroyed || closing) {
            file?.delete()
            return
        }
        val aborted = abortCurrent || phase == Phase.CAMERA
        abortCurrent = false
        if (aborted) {
            file?.delete()
            resetToCamera()
            return
        }
        val duration = event.recordingStats.recordedDurationNanos / 1_000_000_000.0
        if (event.hasError() || file == null || !file.exists() || file.length() == 0L) {
            file?.delete()
            fail("Запись не удалась")
            return
        }
        if (!RecordingGesturePolicy.accepted(duration)) {
            file.delete()
            resetToCamera()
            hint.text = "Слишком коротко — удерживайте дольше"
            hint.setTextColor(0x8CFFFFFF.toInt())
            return
        }
        pendingFile = file
        pendingDuration = duration
        showReviewUi()
    }

    // ---------------------------------------------------------- Предпросмотр

    private fun showReviewUi() {
        phase = Phase.REVIEW
        handler.removeCallbacks(ticker)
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
        timer.text = RecordingGesturePolicy.clock(pendingDuration)
        flipButton.alpha = 0.35f
        flipButton.isEnabled = false
        updateHint()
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
        if (phase != Phase.REVIEW) return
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
        handler.removeCallbacks(ticker)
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
        if (isFinishing || isDestroyed || closing) return
        closing = true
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
        if (resultResolved || isFinishing || isDestroyed) return
        closing = true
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
            color = Color.parseColor("#FF4D4D")
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            if (!isRecording) return
            val inset = stroke / 2f
            val box = RectF(inset, inset, width - inset, height - inset)
            canvas.drawArc(box, -90f, 360f, false, track)
            canvas.drawArc(box, -90f, 360f * progress.coerceIn(0f, 1f), false, paint)
        }
    }

    private class RecordButtonView(context: android.content.Context) : View(context) {
        var isRecording = false
            set(value) {
                field = value
                invalidate()
            }
        var locked = false
            set(value) {
                field = value
                invalidate()
            }

        private val density = resources.displayMetrics.density
        private val outer = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 3f * density
            color = 0xF2FFFFFF.toInt()
        }
        private val inner = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val cx = width / 2f
            val cy = height / 2f
            canvas.drawCircle(cx, cy, width / 2f - outer.strokeWidth, outer)
            if (isRecording) {
                inner.color = Color.parseColor("#FF4D4D")
                if (locked) {
                    // Зафиксированная запись: кнопка становится «стоп».
                    val half = 11f * density
                    canvas.drawRoundRect(cx - half, cy - half, cx + half, cy + half, 5f * density, 5f * density, inner)
                } else {
                    canvas.drawCircle(cx, cy, 16f * density, inner)
                }
            } else {
                inner.color = Color.WHITE
                canvas.drawCircle(cx, cy, 28f * density, inner)
            }
        }
    }
}
