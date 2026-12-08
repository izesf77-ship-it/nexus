package nexus.android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Outline
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.MotionEvent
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
import java.util.Locale

/**
 * Кружок: фронтальная камера, круглый предпросмотр, удержание кнопки.
 *
 * Отдельная Activity, а не SwiftUI-экран: Skip Fuse не умеет встраивать
 * TextureView в иерархию SwiftUI, а без живой картинки запись превращается
 * в кнопку «снимите видео в другом приложении». CameraX берёт на себя
 * ориентацию, выбор размера и кодирование H.264/AAC в mp4 — тот же
 * контейнер, который понимает iOS-плеер.
 */
class VideoNoteRecordActivity : AppCompatActivity() {

    private lateinit var previewView: PreviewView
    private lateinit var ring: RecordRingView
    private lateinit var timer: TextView
    private lateinit var hint: TextView
    private lateinit var recordButton: RecordButtonView
    private lateinit var flipButton: TextView

    private var provider: ProcessCameraProvider? = null
    private var videoCapture: VideoCapture<Recorder>? = null
    private var recording: Recording? = null
    private var outputFile: File? = null
    private var startedAt = 0L
    private var frontCamera = true
    private var cancelled = false
    private var cancelArmed = false
    private var isRecording = false

    private val handler = Handler(Looper.getMainLooper())
    private val ticker = object : Runnable {
        override fun run() {
            if (!isRecording) return
            val elapsed = (System.currentTimeMillis() - startedAt) / 1000.0
            timer.text = String.format(Locale.US, "0:%02d", elapsed.toInt())
            ring.progress = (elapsed / MAX_SECONDS).toFloat().coerceIn(0f, 1f)
            if (elapsed >= MAX_SECONDS) {
                stopRecording()
                return
            }
            handler.postDelayed(this, 100)
        }
    }

    private val permissions =
        registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
            val camera = result[Manifest.permission.CAMERA] == true
            val microphone = result[Manifest.permission.RECORD_AUDIO] == true
            if (camera && microphone) {
                bindCamera()
            } else {
                fail("Нужны камера и микрофон. Разрешите доступ в настройках.")
            }
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.setBackgroundDrawable(ColorDrawable(Color.BLACK))
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        buildInterface()

        val camera = ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA)
        val microphone = ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO)
        if (camera == PackageManager.PERMISSION_GRANTED && microphone == PackageManager.PERMISSION_GRANTED) {
            bindCamera()
        } else {
            permissions.launch(arrayOf(Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO))
        }
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        if (isRecording) {
            cancelled = true
            recording?.stop()
        }
        recording = null
        provider?.unbindAll()
        super.onDestroy()
    }

    // MARK: - Интерфейс

    private fun buildInterface() {
        val root = FrameLayout(this)
        root.setBackgroundColor(Color.BLACK)

        val header = LinearLayout(this)
        header.orientation = LinearLayout.HORIZONTAL
        header.gravity = Gravity.CENTER_VERTICAL
        header.setPadding(dp(18), dp(14), dp(18), 0)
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
            setOnClickListener { cancelAndFinish() }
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
            setOnClickListener {
                if (!isRecording) {
                    frontCamera = !frontCamera
                    bindCamera()
                }
            }
        }
        header.addView(flipButton, LinearLayout.LayoutParams(dp(40), dp(40)))

        val stage = FrameLayout(this)
        root.addView(stage, FrameLayout.LayoutParams(dp(312), dp(312), Gravity.CENTER))

        previewView = PreviewView(this).apply {
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FILL_CENTER
            clipToOutline = true
            outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) {
                    outline.setOval(0, 0, view.width, view.height)
                }
            }
        }
        stage.addView(previewView, FrameLayout.LayoutParams(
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

        val controls = LinearLayout(this)
        controls.orientation = LinearLayout.VERTICAL
        controls.gravity = Gravity.CENTER_HORIZONTAL
        controls.setPadding(0, 0, 0, dp(30))
        root.addView(controls, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.BOTTOM
        ))

        hint = TextView(this).apply {
            text = "Удерживайте · влево — отмена"
            setTextColor(0x8CFFFFFF.toInt())
            textSize = 12f
            gravity = Gravity.CENTER
        }
        controls.addView(hint, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { bottomMargin = dp(18) })

        recordButton = RecordButtonView(this)
        recordButton.contentDescription = "Записать видеосообщение"
        recordButton.setOnTouchListener { _, event -> handleRecordTouch(event) }
        controls.addView(recordButton, LinearLayout.LayoutParams(dp(84), dp(84)))

        setContentView(root)
    }

    private fun handleRecordTouch(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                if (!isRecording) startRecording()
                return true
            }
            MotionEvent.ACTION_MOVE -> {
                if (isRecording) {
                    cancelArmed = event.x < -dp(90)
                    hint.text = if (cancelArmed) "Отпустите, чтобы отменить" else "Удерживайте · влево — отмена"
                    hint.setTextColor(if (cancelArmed) 0xFFFF6B6B.toInt() else 0x8CFFFFFF.toInt())
                }
                return true
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                if (isRecording) {
                    if (cancelArmed) cancelAndFinish() else stopRecording()
                }
                cancelArmed = false
                return true
            }
        }
        return false
    }

    // MARK: - Камера

    private fun bindCamera() {
        val future = ProcessCameraProvider.getInstance(this)
        future.addListener({
            try {
                val provider = future.get()
                this.provider = provider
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
                val capture = VideoCapture.withOutput(recorder)
                provider.unbindAll()
                provider.bindToLifecycle(
                    this,
                    if (frontCamera) CameraSelector.DEFAULT_FRONT_CAMERA else CameraSelector.DEFAULT_BACK_CAMERA,
                    preview,
                    capture
                )
                videoCapture = capture
            } catch (error: Exception) {
                fail("Камера недоступна")
            }
        }, ContextCompat.getMainExecutor(this))
    }

    private fun startRecording() {
        val capture = videoCapture ?: return
        val file = outputFile ?: File(cacheDir, "video-note-${System.currentTimeMillis()}.mp4")
        outputFile = file
        cancelled = false
        val options = FileOutputOptions.Builder(file).build()
        try {
            recording = capture.output
                .prepareRecording(this, options)
                .withAudioEnabled()
                .start(ContextCompat.getMainExecutor(this)) { event -> handleVideoEvent(event) }
        } catch (error: SecurityException) {
            fail("Микрофон занят другим приложением")
            return
        } catch (error: Exception) {
            fail("Не удалось начать запись")
            return
        }
        startedAt = System.currentTimeMillis()
        isRecording = true
        ring.isRecording = true
        ring.progress = 0f
        recordButton.isRecording = true
        timer.visibility = View.VISIBLE
        timer.text = "0:00"
        flipButton.alpha = 0.35f
        hint.text = "Отпустите для отправки"
        hint.setTextColor(0x8CFFFFFF.toInt())
        handler.post(ticker)
    }

    private fun stopRecording() {
        if (!isRecording) return
        isRecording = false
        handler.removeCallbacks(ticker)
        ring.isRecording = false
        recordButton.isRecording = false
        flipButton.alpha = 1f
        recording?.stop()
    }

    private fun cancelAndFinish() {
        cancelled = true
        isRecording = false
        handler.removeCallbacks(ticker)
        recording?.stop()
        outputFile?.delete()
        finish()
    }

    private fun handleVideoEvent(event: VideoRecordEvent) {
        if (event !is VideoRecordEvent.Finalize) return
        handler.removeCallbacks(ticker)
        isRecording = false
        ring.isRecording = false
        recordButton.isRecording = false
        flipButton.alpha = 1f
        recording = null

        val file = outputFile
        if (cancelled) {
            file?.delete()
            return
        }
        if (event.hasError() || file == null || !file.exists() || file.length() == 0L) {
            file?.delete()
            fail("Запись не удалась")
            return
        }
        val duration = event.recordingStats.recordedDurationNanos / 1_000_000_000.0
        // Результат уходит не через setResult: у нативного Swift нет объекта
        // Activity, который его получит. Кладём событие в MediaBridge, и
        // Swift забирает его, как только приложение снова на экране.
        MediaBridge.postVideoNote(file.absolutePath, duration)
        finish()
    }

    private fun fail(message: String) {
        outputFile?.delete()
        MediaBridge.postVideoError(message)
        finish()
    }

    // MARK: - Мелочи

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

    private class RecordRingView(context: android.content.Context) : View(context) {
        var progress = 0f
        var isRecording = false
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 3f * resources.displayMetrics.density
            strokeCap = Paint.Cap.ROUND
            color = Color.parseColor("#FF4D4D")
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            if (!isRecording) return
            val inset = paint.strokeWidth / 2f
            val box = RectF(inset, inset, width - inset, height - inset)
            canvas.drawArc(box, -90f, 360f * progress.coerceIn(0f, 1f), false, paint)
        }
    }

    private class RecordButtonView(context: android.content.Context) : View(context) {
        var isRecording = false
            set(value) {
                field = value
                invalidate()
            }

        private val outer = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 3f * resources.displayMetrics.density
            color = Color.WHITE
        }
        private val inner = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val cx = width / 2f
            val cy = height / 2f
            canvas.drawCircle(cx, cy, width / 2f - outer.strokeWidth, outer)
            inner.color = if (isRecording) Color.parseColor("#FF4D4D") else Color.WHITE
            val radius = if (isRecording) 16f * resources.displayMetrics.density else 28f * resources.displayMetrics.density
            canvas.drawCircle(cx, cy, radius, inner)
        }
    }

    companion object {
        private const val MAX_SECONDS = 60.0
    }
}
