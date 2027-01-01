package nexus.android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import io.livekit.android.renderer.SurfaceViewRenderer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel

/**
 * Полноэкранный экран звонка на настоящем LiveKit Android SDK.
 *
 * Почему Activity, а не SwiftUI-экран: Swift в Fuse-режиме рендерит SwiftUI
 * нативно и не умеет вставлять в него android.view.View. SurfaceViewRenderer
 * удалённого и локального видео может жить только в android-иерархии View.
 * Это тот же компромисс, что у кружков (VideoNotePanel): Swift
 * открывает экран Intent'ом, а состояния и ошибки забирает опросом
 * [LiveKitBridge.takeEvents].
 *
 * Debug-путь без Swift: экран можно открыть обычным adb-Intent'ом с настоящими
 * url/token из ответа `POST /v1/calls/{id}/accept` (см. Android/LIVEKIT.md).
 */
class LiveKitCallActivity : AppCompatActivity(), LiveKitCallSession.Listener {

    private lateinit var remoteRenderer: SurfaceViewRenderer
    private lateinit var localRenderer: SurfaceViewRenderer
    private lateinit var titleView: TextView
    private lateinit var statusView: TextView
    private lateinit var micButton: TextView
    private lateinit var cameraButton: TextView
    private lateinit var flipButton: TextView
    private lateinit var speakerButton: TextView
    private lateinit var hangupButton: TextView

    private var videoCall = false
    private var finishing = false

    /**
     * Свой scope вместо lifecycleScope: Session переживает один экран и не
     * должен зависеть от lifecycle-ktx, которого у Skip-приложения может не быть
     * в compile classpath. Отменяем вместе с onDestroy.
     */
    private val sessionScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private var resumed = false
    private var permissionPending = false
    private var startedCall = false
    private var configured = false

    private val permissions =
        registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
            permissionPending = false
            answered = true
            // Android can dispatch this result before the activity resumes.
            // A late result must not reopen an ended call or start a service
            // while camera/microphone permissions are not usable in background.
            if (canStart()) startWhenVisible()
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        videoCall = intent.getBooleanExtra(EXTRA_VIDEO, false)
        window.setBackgroundDrawable(ColorDrawable(Color.BLACK))
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        buildInterface()

        LiveKitCallSession.listener = this
        val callID = intent.getStringExtra(EXTRA_CALL_ID) ?: ""
        val e2eeKey = LiveKitE2EE.decodeKey(intent.getStringExtra(EXTRA_E2EE_KEY) ?: "")
        if (intent.getStringExtra(EXTRA_URL).isNullOrBlank() ||
            intent.getStringExtra(EXTRA_TOKEN).isNullOrBlank()
        ) {
            LiveKitE2EE.zeroize(e2eeKey)
            LiveKitCallSession.fail("bad_args", "Не переданы url/token LiveKit")
            return
        }
        if (!LiveKitE2EE.validateCallID(callID)) {
            LiveKitE2EE.zeroize(e2eeKey)
            LiveKitCallSession.fail("bad_args", "Не передан call_id звонка")
            return
        }
        // Fail closed и для debug/adb-запуска, который минует LiveKitBridge:
        // экран с пустым/битым ключом не имеет права создавать комнату.
        // Без ключа звонок не начинается, а не «начинается без E2EE».
        if (e2eeKey == null || !LiveKitE2EE.isUsableKey(e2eeKey)) {
            LiveKitCallSession.fail(
                "e2ee_key_missing",
                "E2EE-ключ звонка недоступен: незашифрованный звонок запрещён",
            )
            return
        }
        LiveKitCallSession.configure(
            this,
            sessionScope,
            LiveKitCallSession.Config(
                url = intent.getStringExtra(EXTRA_URL) ?: "",
                token = intent.getStringExtra(EXTRA_TOKEN) ?: "",
                callID = callID,
                video = videoCall,
                microphone = intent.getBooleanExtra(EXTRA_MICROPHONE, true),
                camera = intent.getBooleanExtra(EXTRA_CAMERA, true),
                displayName = intent.getStringExtra(EXTRA_DISPLAY_NAME) ?: "",
                e2eeKey = e2eeKey,
            ),
        )
        LiveKitCallSession.attachRenderers(remoteRenderer, localRenderer)
        titleView.text = LiveKitCallSession.displayName.ifBlank { "Звонок" }
        updateControls()

        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                LiveKitCallSession.hangup("user")
            }
        })

        configured = true
        permissionPending = savedInstanceState?.getBoolean("nexus.call.asking") == true
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putBoolean("nexus.call.asking", permissionPending)
        super.onSaveInstanceState(outState)
    }

    override fun onStart() {
        super.onStart()
        // Activity возвращается из фона (или создана заново): переотправляем
        // текущее состояние, иначе Swift-адаптер, который опрашивает события,
        // пропустит переходы, случившиеся пока его UI был на паузе.
        LiveKitCallSession.syncStateToBridge()
    }

    override fun onResume() {
        super.onResume()
        MediaBridge.callVisible(this, true)
        resumed = true
        if (!finishing) updateControls()
        if (canStart()) requestNeededPermissions()
    }

    override fun onPause() {
        resumed = false
        MediaBridge.callVisible(this, false)
        super.onPause()
    }

    override fun onDestroy() {
        if (LiveKitCallSession.listener === this) {
            LiveKitCallSession.listener = null
            LiveKitCallSession.shutdown()
            LiveKitCallService.stop(this)
        }
        remoteRenderer.release()
        localRenderer.release()
        sessionScope.cancel()
        super.onDestroy()
    }

    // --------------------------------------------------------- LiveKitCallSession

    override fun onSessionChanged() {
        runOnUiThread { if (!finishing) updateControls() }
    }

    override fun onSessionEnded(reason: String) {
        runOnUiThread {
            if (finishing) return@runOnUiThread
            finishing = true
            LiveKitCallService.stop(this)
            finish()
        }
    }

    // ------------------------------------------------------------- permissions

    private fun canStart(): Boolean = configured && resumed && !permissionPending && !startedCall &&
        !finishing && !isFinishing && !isDestroyed && LiveKitCallSession.listener === this

    private var answered = false

    private fun requestNeededPermissions() {
        val needed = mutableListOf<String>()
        if (!hasPermission(Manifest.permission.RECORD_AUDIO)) needed += Manifest.permission.RECORD_AUDIO
        if (videoCall && !hasPermission(Manifest.permission.CAMERA)) needed += Manifest.permission.CAMERA
        // Notification permission is handled separately by NexusPush. Android
        // does not require POST_NOTIFICATIONS to enter the foreground.
        if (needed.isEmpty() || answered) {
            startWhenVisible()
            return
        }
        permissionPending = true
        try {
            permissions.launch(needed.toTypedArray())
        } catch (_: RuntimeException) {
            permissionPending = false
            LiveKitCallSession.fail("permission", "Не удалось запросить разрешения для звонка")
        }
    }

    private fun startWhenVisible() {
        if (!canStart()) return
        if (!hasPermission(Manifest.permission.RECORD_AUDIO)) {
            LiveKitCallSession.fail("permission", "Для звонка нужен доступ к микрофону")
            return
        }
        if (videoCall && !hasPermission(Manifest.permission.CAMERA)) {
            LiveKitCallSession.fail("permission", "Для видеозвонка нужен доступ к камере")
            return
        }
        startedCall = true
        LiveKitCallService.start(this, videoCall)
        LiveKitCallSession.connect()
    }

    private fun hasPermission(permission: String): Boolean =
        ContextCompat.checkSelfPermission(this, permission) == PackageManager.PERMISSION_GRANTED

    // ------------------------------------------------------------------- view

    private fun buildInterface() {
        val root = FrameLayout(this)
        root.setBackgroundColor(Color.BLACK)

        remoteRenderer = SurfaceViewRenderer(this).apply {
            setBackgroundColor(Color.BLACK)
        }
        root.addView(remoteRenderer, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT,
        ))

        val header = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(20), dp(22), dp(20), 0)
        }
        root.addView(header, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.TOP,
        ))

        titleView = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 20f
            gravity = Gravity.CENTER
            maxLines = 1
        }
        header.addView(titleView, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ))

        statusView = TextView(this).apply {
            setTextColor(0xB3FFFFFF.toInt())
            textSize = 13f
            gravity = Gravity.CENTER
            setPadding(0, dp(6), 0, 0)
        }
        header.addView(statusView, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ))

        localRenderer = SurfaceViewRenderer(this).apply {
            setBackgroundColor(0x33000000)
            visibility = View.GONE
        }
        root.addView(localRenderer, FrameLayout.LayoutParams(dp(104), dp(146), Gravity.TOP or Gravity.END).apply {
            topMargin = dp(96)
            rightMargin = dp(16)
        })

        val controls = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            setPadding(dp(12), 0, dp(12), dp(30))
        }
        root.addView(controls, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.BOTTOM,
        ))

        micButton = controlButton("Мик", "Микрофон") {
            LiveKitCallSession.setMicrophoneEnabled(!LiveKitBridge.isMicrophoneEnabled())
        }
        cameraButton = controlButton("Кам", "Камера") {
            if (videoCall) LiveKitCallSession.setCameraEnabled(!LiveKitBridge.isCameraEnabled())
        }
        flipButton = controlButton("⟲", "Переключить камеру") {
            LiveKitCallSession.switchCamera()
        }
        speakerButton = controlButton("Звук", "Динамик") {
            LiveKitCallSession.setSpeakerEnabled(!LiveKitBridge.isSpeakerEnabled())
        }
        hangupButton = controlButton("✕", "Завершить звонок", red = true) {
            LiveKitCallSession.hangup("user")
        }

        controls.addView(micButton, controlParams())
        controls.addView(cameraButton, controlParams())
        controls.addView(flipButton, controlParams())
        controls.addView(speakerButton, controlParams())
        controls.addView(hangupButton, controlParams())

        cameraButton.visibility = if (videoCall) View.VISIBLE else View.GONE
        flipButton.visibility = if (videoCall) View.VISIBLE else View.GONE

        setContentView(root)
    }

    private fun updateControls() {
        val state = LiveKitBridge.roomState()
        val e2ee = LiveKitBridge.isE2EEActive()
        val base = when (state) {
            "connecting" -> "Соединяем…"
            "connected" -> if (videoCall) "Видеозвонок" else "Аудиозвонок"
            "reconnecting" -> "Переподключение…"
            "disconnected" -> "Завершено"
            else -> "Подготовка…"
        }
        // «E2EE» показываем только после подтверждения SDK (E2EEState.OK);
        // до этого честное «шифруем…»/«E2EE не подтверждён».
        statusView.text = when {
            e2ee -> "$base · E2EE"
            state == "connected" -> "$base · E2EE не подтверждён"
            else -> base
        }
        val mic = LiveKitBridge.isMicrophoneEnabled()
        micButton.text = if (mic) "Мик" else "Мик✕"
        micButton.setTextColor(if (mic) Color.WHITE else MUTED_RED)

        if (videoCall) {
            val camera = LiveKitBridge.isCameraEnabled()
            cameraButton.text = if (camera) "Кам" else "Кам✕"
            cameraButton.setTextColor(if (camera) Color.WHITE else MUTED_RED)
            flipButton.alpha = if (camera) 1f else 0.4f
            flipButton.isEnabled = camera
        }
        val speaker = LiveKitBridge.isSpeakerEnabled()
        speakerButton.setTextColor(if (speaker) Color.WHITE else MUTED_RED)
        hangupButton.setTextColor(Color.WHITE)
    }

    // ---------------------------------------------------------------- helpers

    private fun controlButton(label: String, description: String, red: Boolean = false, onClick: () -> Unit): TextView {
        return TextView(this).apply {
            text = label
            contentDescription = description
            textSize = 13f
            gravity = Gravity.CENTER
            setTextColor(Color.WHITE)
            background = if (red) {
                circleBackground(0xFFE53935.toInt())
            } else {
                circleBackground(CONTROL_BG)
            }
            isClickable = true
            isFocusable = true
            setOnClickListener { onClick() }
        }
    }

    private fun controlParams(): LinearLayout.LayoutParams =
        LinearLayout.LayoutParams(dp(62), dp(62)).apply {
            leftMargin = dp(7)
            rightMargin = dp(7)
        }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    private fun circleBackground(color: Int): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(color)
        }

    companion object {
        const val EXTRA_URL = "nexus.livekit.url"
        const val EXTRA_TOKEN = "nexus.livekit.token"
        const val EXTRA_CALL_ID = "nexus.livekit.callID"
        const val EXTRA_E2EE_KEY = "nexus.livekit.e2eeKey"
        const val EXTRA_VIDEO = "nexus.livekit.video"
        const val EXTRA_MICROPHONE = "nexus.livekit.microphone"
        const val EXTRA_CAMERA = "nexus.livekit.camera"
        const val EXTRA_DISPLAY_NAME = "nexus.livekit.displayName"

        private const val CONTROL_BG = 0x33FFFFFF
        private val MUTED_RED = 0xFFFF6B6B.toInt()
    }
}
