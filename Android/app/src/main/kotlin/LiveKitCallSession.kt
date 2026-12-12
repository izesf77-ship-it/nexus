package nexus.android

import android.content.Context
import android.util.Log
import android.view.View
import com.twilio.audioswitch.AudioDevice
import io.livekit.android.ConnectOptions
import io.livekit.android.LiveKit
import io.livekit.android.events.RoomEvent
import io.livekit.android.renderer.SurfaceViewRenderer
import io.livekit.android.room.Room
import io.livekit.android.room.participant.RemoteParticipant
import io.livekit.android.room.track.CameraPosition
import io.livekit.android.room.track.LocalVideoTrack
import io.livekit.android.room.track.Track
import io.livekit.android.room.track.VideoTrack
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * Одна живая LiveKit-комната на процесс: подключение, публикация микрофона и
 * камеры, рендер удалённого видео, маршрут звука и события для Swift.
 *
 * Владелец объекта — [LiveKitCallActivity]; Swift трогает его только через
 * статические методы [LiveKitBridge]. Комната живёт в Activity, а не в
 * foreground-сервисе: сервис [LiveKitCallService] только держит процесс
 * живым и показывает уведомление, медиа-сессией он не управляет (так меньше
 * состояний, которые нельзя проверить без устройства).
 *
 * Потоки: события LiveKit приходят в scope Activity (Main), поэтому View и
 * флаги меняются на главном потоке. Управляющие методы можно звать из любого
 * потока — они только ставят задачу в scope.
 */
object LiveKitCallSession {
    private const val TAG = "NexusLiveKitSession"

    /** Колбэки для Activity: перерисовать интерфейс / закрыть экран. */
    interface Listener {
        fun onSessionChanged()
        fun onSessionEnded(reason: String)
    }

    data class Config(
        val url: String,
        val token: String,
        val video: Boolean,
        val microphone: Boolean,
        val camera: Boolean,
        val displayName: String,
    )

    @Volatile
    var listener: Listener? = null

    private var appContext: Context? = null
    private var scope: CoroutineScope? = null
    private var config: Config? = null

    private var room: Room? = null
    private var eventJob: Job? = null
    private var remoteRenderer: SurfaceViewRenderer? = null
    private var localRenderer: SurfaceViewRenderer? = null
    private var remoteVideoTrack: VideoTrack? = null
    private var localVideoTrack: LocalVideoTrack? = null

    private val started = AtomicBoolean(false)
    private val ending = AtomicBoolean(false)

    @Volatile
    private var connectStarted: Boolean = false

    @Volatile
    private var microphoneEnabled: Boolean = false

    @Volatile
    private var cameraEnabled: Boolean = false

    @Volatile
    private var speakerEnabled: Boolean = true

    @Volatile
    private var frontCamera: Boolean = true

    /** Конфиг последнего экрана — Activity читает имя собеседника для заголовка. */
    val displayName: String
        get() = config?.displayName ?: ""

    val isVideoCall: Boolean
        get() = config?.video == true

    /** Вызывается из onCreate Activity, до запроса разрешений. */
    fun configure(context: Context, scope: CoroutineScope, config: Config) {
        appContext = context.applicationContext
        this.scope = scope
        this.config = config
        microphoneEnabled = false
        cameraEnabled = false
        speakerEnabled = true
        frontCamera = true
        connectStarted = false
        started.set(true)
        LiveKitBridge.updateSnapshot("idle", true, false, false, true, 0)
        LiveKitBridge.postState("idle")
    }

    /** Рендереры созданы в иерархии View — передаём их сессии. */
    fun attachRenderers(remote: SurfaceViewRenderer, local: SurfaceViewRenderer) {
        remoteRenderer = remote
        localRenderer = local
        room?.let { attachRenderersToRoom(it) }
    }

    /**
     * Создаёт Room и подключается. Вызывается после того, как пользователь
     * выдал RECORD_AUDIO/CAMERA. Повторный вызов игнорируется.
     */
    fun connect() {
        if (!started.get() || connectStarted) return
        connectStarted = true
        val cfg = config ?: return
        val ctx = appContext
        val sc = scope
        if (ctx == null || sc == null) {
            fail("no_context", "Android-контекст недоступен")
            return
        }
        val created = try {
            LiveKit.create(ctx)
        } catch (e: Throwable) {
            Log.e(TAG, "LiveKit.create failed", e)
            fail("sdk_init", "LiveKit Android SDK не инициализировался: ${e.message}")
            return
        }
        room = created
        attachRenderersToRoom(created)
        // Слушатель событий ставим до connect(): Connected/TrackSubscribed,
        // пришедшие сразу после подключения, иначе потеряются.
        eventJob = sc.launch {
            try {
                created.events.events.collect { event -> handleEvent(event) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                Log.w(TAG, "room events collector stopped", e)
            }
        }
        notifyState("connecting", force = true)
        sc.launch { performConnect(created, cfg) }
    }

    // ------------------------------------------------------------- управление

    fun setMicrophoneEnabled(enabled: Boolean): Boolean {
        val current = room ?: return false
        val sc = scope ?: return false
        sc.launch {
            try {
                val ok = current.localParticipant.setMicrophoneEnabled(enabled)
                if (ok) {
                    microphoneEnabled = enabled
                    LiveKitBridge.postFlag("microphone", enabled)
                    notifyState("connected")
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                Log.w(TAG, "setMicrophoneEnabled($enabled) failed", e)
                LiveKitBridge.postError("Микрофон: ${e.message ?: e.javaClass.simpleName}")
            }
        }
        return true
    }

    fun setCameraEnabled(enabled: Boolean): Boolean {
        val current = room ?: return false
        val sc = scope ?: return false
        sc.launch {
            try {
                val ok = current.localParticipant.setCameraEnabled(enabled)
                if (ok) {
                    cameraEnabled = enabled
                    LiveKitBridge.postFlag("camera", enabled)
                    if (enabled) attachLocalPreview(current) else releaseLocalPreview()
                    notifyState("connected")
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                Log.w(TAG, "setCameraEnabled($enabled) failed", e)
                LiveKitBridge.postError("Камера: ${e.message ?: e.javaClass.simpleName}")
            }
        }
        return true
    }

    fun switchCamera(): Boolean {
        val current = room ?: return false
        val sc = scope ?: return false
        sc.launch {
            try {
                val track = current.localParticipant
                    .getTrackPublication(Track.Source.CAMERA)?.track as? LocalVideoTrack
                if (track == null) {
                    LiveKitBridge.postError("Камера выключена")
                    return@launch
                }
                frontCamera = !frontCamera
                track.switchCamera(position = if (frontCamera) CameraPosition.FRONT else CameraPosition.BACK)
                localRenderer?.setMirror(frontCamera)
                LiveKitBridge.postCameraSwitched(frontCamera)
                notifyState("connected")
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                Log.w(TAG, "switchCamera failed", e)
                LiveKitBridge.postError("Переключение камеры: ${e.message ?: e.javaClass.simpleName}")
            }
        }
        return true
    }

    fun setSpeakerEnabled(enabled: Boolean): Boolean {
        if (!started.get()) return false
        speakerEnabled = enabled
        applySpeakerRoute(enabled)
        LiveKitBridge.postFlag("speaker", enabled)
        notifyState("connected")
        return true
    }

    /** Кнопка «завершить» на родном экране и вызов из Swift. */
    fun hangup(reason: String): Boolean {
        if (!started.get()) return false
        val sc = scope
        if (sc != null) {
            sc.launch { finishSession(reason, null) }
        } else {
            finishSession(reason, null)
        }
        return true
    }

    /** Activity уходит (onDestroy): ресурсы освобождаем синхронно. */
    fun shutdown() {
        if (started.get()) finishSession("activity_closed", null)
    }

    /** Отказ в разрешениях/ошибка до подключения: закрываем экран с причиной. */
    fun fail(reason: String, message: String?) {
        LiveKitBridge.postError(message ?: reason)
        finishSession(reason, message)
    }

    // --------------------------------------------------------------- private

    private suspend fun performConnect(current: Room, cfg: Config) {
        try {
            // audio/video=false: публикацию включаем сами, чтобы стартовое
            // состояние (микрофон выключен, камера выключена) было честным.
            current.connect(
                cfg.url,
                cfg.token,
                ConnectOptions(autoSubscribe = true, audio = false, video = false),
            )
            notifyState("connected", force = true)
            applySpeakerRoute(speakerEnabled)
            if (cfg.microphone) {
                val micOk = current.localParticipant.setMicrophoneEnabled(true)
                if (micOk) {
                    microphoneEnabled = true
                    LiveKitBridge.postFlag("microphone", true)
                } else {
                    LiveKitBridge.postError("Не удалось включить микрофон")
                }
            }
            if (cfg.video && cfg.camera) {
                val cameraOk = current.localParticipant.setCameraEnabled(true)
                if (cameraOk) {
                    cameraEnabled = true
                    LiveKitBridge.postFlag("camera", true)
                    attachLocalPreview(current)
                } else {
                    LiveKitBridge.postError("Не удалось включить камеру")
                }
            }
            notifyState("connected", force = true)
            listener?.onSessionChanged()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            Log.e(TAG, "connect failed", e)
            fail("connect", "Не удалось подключиться к LiveKit: ${e.message ?: e.javaClass.simpleName}")
        }
    }

    private fun handleEvent(event: RoomEvent) {
        if (ending.get()) return
        when (event) {
            is RoomEvent.Connected -> notifyState("connected")
            is RoomEvent.Reconnecting -> notifyState("reconnecting")
            is RoomEvent.Reconnected -> notifyState("connected")
            is RoomEvent.Disconnected -> {
                val reason = event.reason.name.lowercase()
                finishSession(reason, event.error?.message)
            }
            is RoomEvent.ParticipantConnected -> {
                LiveKitBridge.postParticipants(room?.remoteParticipants?.size ?: 0)
                listener?.onSessionChanged()
            }
            is RoomEvent.ParticipantDisconnected -> {
                LiveKitBridge.postParticipants(room?.remoteParticipants?.size ?: 0)
                listener?.onSessionChanged()
            }
            is RoomEvent.TrackSubscribed -> {
                val track = event.track
                if (track is VideoTrack) bindRemoteVideo(track, event.participant)
            }
            is RoomEvent.TrackUnsubscribed -> {
                val track = event.track
                if (track is VideoTrack) unbindRemoteVideo(track)
            }
            is RoomEvent.ActiveSpeakersChanged -> {
                val identities = event.speakers.mapNotNull { it.identity?.value }
                LiveKitBridge.postSpeaking(identities)
            }
            is RoomEvent.FailedToConnect -> {
                val error = event.error
                finishSession("error", "Не удалось подключиться: ${error.message ?: error.javaClass.simpleName}")
            }
            else -> Unit
        }
    }

    private fun attachRenderersToRoom(current: Room) {
        remoteRenderer?.let { renderer ->
            runCatching { current.initVideoRenderer(renderer) }
                .onFailure { Log.w(TAG, "remote renderer init failed", it) }
        }
        localRenderer?.let { renderer ->
            runCatching { current.initVideoRenderer(renderer) }
                .onFailure { Log.w(TAG, "local renderer init failed", it) }
        }
    }

    private fun bindRemoteVideo(track: VideoTrack, participant: RemoteParticipant) {
        val previous = remoteVideoTrack
        if (previous === track) return
        remoteRenderer?.let { renderer ->
            previous?.removeRenderer(renderer)
            track.addRenderer(renderer)
            renderer.visibility = View.VISIBLE
        }
        remoteVideoTrack = track
        val name = participant.name ?: participant.identity?.value
        LiveKitBridge.postRemoteVideo(true, name)
        listener?.onSessionChanged()
    }

    private fun unbindRemoteVideo(track: VideoTrack? = null) {
        val current = remoteVideoTrack ?: return
        if (track != null && current !== track) return
        remoteRenderer?.let { renderer -> runCatching { current.removeRenderer(renderer) } }
        remoteVideoTrack = null
        LiveKitBridge.postRemoteVideo(false, null)
        listener?.onSessionChanged()
    }

    private fun attachLocalPreview(current: Room) {
        val renderer = localRenderer ?: return
        val track = current.localParticipant
            .getTrackPublication(Track.Source.CAMERA)?.track as? LocalVideoTrack ?: return
        if (localVideoTrack !== track) {
            localVideoTrack?.let { runCatching { it.removeRenderer(renderer) } }
            localVideoTrack = track
            track.addRenderer(renderer)
        }
        renderer.setMirror(frontCamera)
        renderer.visibility = View.VISIBLE
    }

    private fun releaseLocalPreview() {
        val renderer = localRenderer ?: return
        localVideoTrack?.let { runCatching { it.removeRenderer(renderer) } }
        localVideoTrack = null
        renderer.visibility = View.GONE
    }

    /**
     * Маршрут звука: Speakerphone / Earpiece. Меняем и приоритет устройств, и
     * текущее устройство, потому что смена preferredDeviceList сама по себе не
     * переключает уже активный маршрут.
     */
    private fun applySpeakerRoute(speaker: Boolean) {
        val handler = room?.audioSwitchHandler ?: return
        try {
            handler.preferredDeviceList = if (speaker) SPEAKER_FIRST else EARPIECE_FIRST
            val devices = handler.availableAudioDevices
            val target = if (speaker) {
                devices.firstOrNull { it is AudioDevice.Speakerphone }
            } else {
                devices.firstOrNull { it is AudioDevice.Earpiece }
            }
            if (target != null) handler.selectDevice(target)
        } catch (e: Throwable) {
            Log.w(TAG, "audio route failed", e)
        }
    }

    private fun notifyState(next: String, force: Boolean = false) {
        val previous = LiveKitBridge.roomState()
        val active = started.get() && next != "disconnected" && next != "idle"
        if (force || previous != next) LiveKitBridge.postState(next)
        LiveKitBridge.updateSnapshot(
            next,
            active,
            microphoneEnabled,
            cameraEnabled,
            speakerEnabled,
            room?.remoteParticipants?.size ?: 0,
        )
        listener?.onSessionChanged()
    }

    private fun finishSession(reason: String, message: String?) {
        if (!ending.compareAndSet(false, true)) return
        try {
            eventJob?.cancel()
            eventJob = null
            unbindRemoteVideo()
            releaseLocalPreview()
            val current = room
            room = null
            if (current != null) {
                try {
                    current.disconnect()
                } catch (e: Throwable) {
                    Log.w(TAG, "disconnect failed", e)
                }
                try {
                    current.release()
                } catch (e: Throwable) {
                    Log.w(TAG, "release failed", e)
                }
            }
            started.set(false)
            connectStarted = false
            config = null
            scope = null
            appContext = null
            LiveKitBridge.updateSnapshot("disconnected", false, false, false, speakerEnabled, 0)
            LiveKitBridge.postState("disconnected", reason, message)
            LiveKitBridge.postEnded(reason, message)
            listener?.onSessionEnded(reason)
        } finally {
            ending.set(false)
        }
    }

    private val SPEAKER_FIRST: List<Class<out AudioDevice>> = listOf(
        AudioDevice.Speakerphone::class.java,
        AudioDevice.WiredHeadset::class.java,
        AudioDevice.BluetoothHeadset::class.java,
        AudioDevice.Earpiece::class.java,
    )

    private val EARPIECE_FIRST: List<Class<out AudioDevice>> = listOf(
        AudioDevice.Earpiece::class.java,
        AudioDevice.WiredHeadset::class.java,
        AudioDevice.BluetoothHeadset::class.java,
        AudioDevice.Speakerphone::class.java,
    )
}
