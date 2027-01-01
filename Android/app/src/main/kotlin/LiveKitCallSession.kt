package nexus.android

import android.content.Context
import android.media.AudioManager
import android.util.Log
import android.view.View
import com.twilio.audioswitch.AudioDevice
import com.twilio.audioswitch.AudioDeviceChangeListener
import io.livekit.android.ConnectOptions
import io.livekit.android.LiveKit
import io.livekit.android.RoomOptions
import io.livekit.android.e2ee.E2EEOptions
import io.livekit.android.e2ee.E2EEState
import io.livekit.android.e2ee.KeyProvider
import io.livekit.android.events.RoomEvent
import io.livekit.android.renderer.SurfaceViewRenderer
import io.livekit.android.room.Room
import io.livekit.android.room.participant.RemoteParticipant
import io.livekit.android.room.track.CameraPosition
import io.livekit.android.room.track.LocalVideoTrack
import io.livekit.android.room.track.Track
import io.livekit.android.room.track.VideoTrack
import io.livekit.android.room.track.video.CameraCapturerUtils
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import livekit.org.webrtc.CameraVideoCapturer
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlin.coroutines.resume

/**
 * Одна живая LiveKit-комната на процесс: подключение, публикация микрофона и
 * камеры, рендер удалённого видео, маршрут звука и события для Swift.
 *
 * E2EE обязателен: комната создаётся только с `RoomOptions(e2eeOptions = …)`
 * из [LiveKitE2EE] и 32-байтным MLS-ключом звонка. Нет ключа — комната не
 * создаётся, звонок завершается с reason `e2ee_key_missing`. SDK подтверждает
 * шифрование событием `RoomEvent.TrackE2EEStateEvent(E2EEState.OK)`; только
 * после этого в событие `e2ee` уходит active=true. Ошибка E2EE
 * (`MISSING_KEY`/`ENCRYPTION_FAILED`/`DECRYPTION_FAILED`/`INTERNAL_ERROR`)
 * завершает звонок: продолжать в plaintext или отдавать нерасшифровываемое
 * медиа нельзя (docs/calls/E2EE.md §2.3, §7.2).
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
    /** Сколько ждём CameraSwitchHandler, прежде чем честно сказать «не ответила». */
    private const val CAMERA_SWITCH_TIMEOUT_MS = 5_000L

    /** Колбэки для Activity: перерисовать интерфейс / закрыть экран. */
    interface Listener {
        fun onSessionChanged()
        fun onSessionEnded(reason: String)
    }

    data class Config(
        val url: String,
        val token: String,
        /** Серверный id звонка: к нему привязан MLS-ключ, он же фильтр событий. */
        val callID: String,
        val video: Boolean,
        val microphone: Boolean,
        val camera: Boolean,
        val displayName: String,
        /**
         * 32 сырых байта MLS-ключа, уже декодированные из Base64URL.
         * Затираются сразу после передачи в LiveKit SDK ([connect]).
         */
        val e2eeKey: ByteArray,
    ) {
        /**
         * data class по умолчанию печатает все поля, включая ключ и LiveKit
         * JWT. Переопределяем: значения не должны попасть ни в один лог.
         */
        override fun toString(): String =
            "Config(url=$url, token=<redacted>, callID=$callID, video=$video, " +
                "microphone=$microphone, camera=$camera, displayName=$displayName, " +
                "e2eeKey=<redacted>)"
    }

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

    /**
     * Фактический маршрут звука последнего живого звонка: speaker | earpiece |
     * bluetooth | headphones. Нужен Swift-слою (`AndroidLiveKit.audioRoute()`),
     * чтобы общий NXCallService показывал маршрут, а не последнюю нажатую
     * кнопку. Меняется по AudioSwitch-событиям, а не по намерению вызвать
     * setSpeakerEnabled.
     */
    @Volatile
    private var currentRoute: String = "earpiece"

    @Volatile
    private var frontCamera: Boolean = true

    /**
     * Защита от параллельных нажатий «переключить камеру»: пока один захват
     * перезапускается, второй запрос получает честную ошибку, а не гонку
     * двух switchCamera на одном capturer.
     */
    @Volatile
    private var cameraSwitchInProgress: Boolean = false

    /**
     * true только после E2EEState.OK от SDK. Ключ в SDK и «шифрование
     * работает» — разные вещи: UI обязан ждать подтверждения.
     */
    @Volatile
    private var e2eeActive: Boolean = false

    /**
     * Короткое окно после смены MLS-ключа ([setE2EEKey]): кадры старой эпохи
     * ещё в полёте, их DECRYPTION_FAILED — ожидаемый разрыв, а не повод рвать
     * звонок. Сбрасывается на E2EEState.OK. Вне ротации любая ошибка
     * расшифровки по-прежнему терминальна (fail closed).
     */
    @Volatile
    private var e2eeRotationGrace: Boolean = false

    /**
     * Shared-key провайдер живёт столько же, сколько звонок: RoomOptions держит
     * его сам, но явная ссылка делает владение ключом видимым и обнуляемым в
     * [finishSession].
     */
    private var e2eeKeyProvider: KeyProvider? = null

    /**
     * Слушатель AudioSwitch: подключили/вынули гарнитуру, появился Bluetooth —
     * маршрут меняет система. Swift-слой обязан узнать о факте, поэтому каждое
     * изменение уходит событием `audioRoute`, а не выводится из кнопки.
     */
    private val audioDeviceListener = object : AudioDeviceChangeListener {
        override fun invoke(audioDevices: List<AudioDevice>, selectedAudioDevice: AudioDevice?) {
            applyRouteFromDevice(selectedAudioDevice)
        }
    }

    /**
     * Потеря/возврат аудиофокуса (входящий GSM-звонок, будильник, другой
     * мессенджер) — это системное прерывание. Событие `audioFocus` переводит
     * общий NXCallService в состояние «звук приостановлен», микрофон глушится.
     */
    private val audioFocusListener = AudioManager.OnAudioFocusChangeListener { focus ->
        when (focus) {
            AudioManager.AUDIOFOCUS_GAIN -> LiveKitBridge.postAudioFocus(true, callID)
            AudioManager.AUDIOFOCUS_LOSS,
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK,
            -> LiveKitBridge.postAudioFocus(false, callID)
            else -> Unit
        }
    }

    /** Конфиг последнего экрана — Activity читает имя собеседника для заголовка. */
    val displayName: String
        get() = config?.displayName ?: ""

    /** Серверный id текущего звонка ("" — звонок ещё не сконфигурирован). */
    val callID: String
        get() = config?.callID ?: ""

    val isVideoCall: Boolean
        get() = config?.video == true

    /**
     * Фактический аудиомаршрут: speaker | earpiece | bluetooth | headphones.
     * Swift-слой (`AndroidLiveKit.audioRoute()`) отдаёт его общему
     * NXCallPlatformAudio.refreshRoute(), а не угадывает по кнопке.
     */
    fun audioRoute(): String = currentRoute

    /** Вызывается из onCreate Activity, до запроса разрешений. */
    fun configure(context: Context, scope: CoroutineScope, config: Config) {
        appContext = context.applicationContext
        this.scope = scope
        this.config = config
        microphoneEnabled = false
        cameraEnabled = false
        // Аудиозвонок начинается с уха (receiver), видеозвонок — с динамика:
        // ровно то, что общий NXCallService кладёт в начальное состояние
        // (NXCallSession.isSpeakerOn = kind == .video). Раньше оба вида
        // стартовали с динамика, и UI расходился с фактическим маршрутом.
        speakerEnabled = config.video
        currentRoute = if (config.video) "speaker" else "earpiece"
        frontCamera = true
        cameraSwitchInProgress = false
        e2eeActive = false
        e2eeRotationGrace = false
        e2eeKeyProvider = null
        connectStarted = false
        started.set(true)
        LiveKitBridge.updateSnapshot("idle", true, false, false, speakerEnabled, false, 0)
        LiveKitBridge.postState("idle", callID = config.callID)
        LiveKitBridge.postAudioRoute(currentRoute, config.callID)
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
     *
     * Fail closed: без MLS-ключа комната не создаётся вообще
     * ([LiveKitE2EE.buildOptions] == null) — «поднять без E2EE и потом
     * включить» здесь невозможно by construction.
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
        if (!LiveKitE2EE.isUsableKey(cfg.e2eeKey)) {
            fail("e2ee_key_missing", "E2EE-ключ звонка не передан: звонок невозможен")
            return
        }
        // BaseKeyProvider enters native WebRTC immediately. LiveKit.create()
        // normally initializes the library, but our provider precedes create.
        try {
            LiveKit.init(ctx)
        } catch (e: Throwable) {
            Log.e(TAG, "WebRTC initialization failed: ${e.javaClass.simpleName}")
            fail("sdk_init", "Не удалось запустить медиамодуль звонка")
            return
        }
        val e2eeOptions: E2EEOptions = try {
            LiveKitE2EE.buildOptions(cfg.e2eeKey)
        } catch (e: Throwable) {
            Log.e(TAG, "E2EE setup failed", e)
            null
        } ?: run {
            fail("e2ee_key_missing", "E2EE-ключ звонка не принят LiveKit SDK: звонок невозможен")
            return
        }
        // Ключ уже в frame cryptor; в Kotlin-памяти и в Config он больше не
        // нужен. Затираем, чтобы он не жил дольше connect.
        LiveKitE2EE.zeroize(cfg.e2eeKey)
        e2eeKeyProvider = e2eeOptions.keyProvider
        val created = try {
            LiveKit.create(
                ctx,
                RoomOptions(e2eeOptions = e2eeOptions),
            )
        } catch (e: Throwable) {
            Log.e(TAG, "LiveKit.create failed", e)
            e2eeKeyProvider = null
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
                    LiveKitBridge.postFlag("microphone", enabled, callID)
                    notifyState("connected")
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                Log.w(TAG, "setMicrophoneEnabled($enabled) failed", e)
                LiveKitBridge.postError("Микрофон: ${e.message ?: e.javaClass.simpleName}", callID)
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
                    LiveKitBridge.postFlag("camera", enabled, callID)
                    if (enabled) attachLocalPreview(current) else releaseLocalPreview()
                    notifyState("connected")
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                Log.w(TAG, "setCameraEnabled($enabled) failed", e)
                LiveKitBridge.postError("Камера: ${e.message ?: e.javaClass.simpleName}", callID)
            }
        }
        return true
    }

    fun switchCamera(): Boolean {
        val current = room ?: return false
        val sc = scope ?: return false
        sc.launch {
            if (cameraSwitchInProgress) {
                LiveKitBridge.postCameraSwitchFailed("Переключение камеры уже выполняется", callID)
                return@launch
            }
            cameraSwitchInProgress = true
            try {
                when (val outcome = performCameraSwitch(current)) {
                    is CameraSwitchOutcome.Switched -> {
                        // Зеркало/состояние меняются только после того, как
                        // capturer подтвердил переключение. До этого — ни
                        // frontCamera, ни localRenderer.setMirror не трогаем.
                        if (ending.get() || room == null) return@launch
                        frontCamera = outcome.front
                        localRenderer?.setMirror(outcome.front)
                        LiveKitBridge.postCameraSwitched(outcome.front, callID)
                        notifyState("connected")
                    }
                    is CameraSwitchOutcome.Failed -> {
                        if (ending.get() || room == null) return@launch
                        Log.w(TAG, "switchCamera failed: ${outcome.message}")
                        LiveKitBridge.postError("Переключение камеры: ${outcome.message}", callID)
                        LiveKitBridge.postCameraSwitchFailed(outcome.message, callID)
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                Log.w(TAG, "switchCamera failed", e)
                if (!ending.get() && room != null) {
                    val message = "Переключение камеры: ${e.message ?: e.javaClass.simpleName}"
                    LiveKitBridge.postError(message, callID)
                    LiveKitBridge.postCameraSwitchFailed(message, callID)
                }
            } finally {
                cameraSwitchInProgress = false
            }
        }
        return true
    }

    /**
     * Настоящее переключение камеры опубликованного трека.
     *
     * `LocalVideoTrack.switchCamera(position)` из SDK 2.32.0 сам по себе не
     * годится: он возвращает Unit, ошибку только пишет в лог, а если камера
     * нужной позиции не найдена — молча переключает на «следующую». Здесь
     * позиция ищется явно (без fallback), переключение идёт через
     * [CameraVideoCapturer.switchCamera] с CameraSwitchHandler, и успехом
     * считается только колбэк onCameraSwitchDone с ожидаемой стороной.
     * Публикация, sender, аудио и E2EE при этом не пересоздаются.
     */
    private suspend fun performCameraSwitch(current: Room): CameraSwitchOutcome {
        val ctx = appContext ?: return CameraSwitchOutcome.Failed("Android-контекст недоступен")
        val publication = current.localParticipant.getTrackPublication(Track.Source.CAMERA)
            ?: return CameraSwitchOutcome.Failed("Камера не опубликована")
        if (publication.muted) return CameraSwitchOutcome.Failed("Камера выключена")
        val track = publication.track as? LocalVideoTrack
            ?: return CameraSwitchOutcome.Failed("Камера не опубликована")
        val capturer = track.capturer as? CameraVideoCapturer
            ?: return CameraSwitchOutcome.Failed("Камера не поддерживает переключение")
        val enumerator = try {
            CameraCapturerUtils.createCameraEnumerator(ctx)
        } catch (e: Throwable) {
            Log.w(TAG, "camera enumerator unavailable", e)
            return CameraSwitchOutcome.Failed("Список камер недоступен")
        }
        // Текущая позиция — из фактических options трека (их выставляет SDK
        // при создании трека и обновляем мы после успешного переключения),
        // а не из отдельного флага, который мог разойтись с реальностью.
        val currentPosition = track.options.position
            ?: if (frontCamera) CameraPosition.FRONT else CameraPosition.BACK
        val targetPosition = CameraSwitchPolicy.target(currentPosition)
        val targetDeviceId = CameraSwitchPolicy.findDeviceId(enumerator, targetPosition)
            ?: return CameraSwitchOutcome.Failed(
                if (targetPosition == CameraPosition.FRONT) "Фронтальная камера недоступна"
                else "Задняя камера недоступна",
            )
        if (targetDeviceId == track.options.deviceId) {
            return CameraSwitchOutcome.Failed("Другая камера не найдена")
        }
        val expectedFront = targetPosition == CameraPosition.FRONT
        val callback = withTimeoutOrNull(CAMERA_SWITCH_TIMEOUT_MS) {
            switchCameraCapturer(capturer, targetDeviceId)
        } ?: return CameraSwitchOutcome.Failed("Камера не ответила на переключение")
        val reportedFront = when (callback) {
            is CameraSwitchCallback.Failed -> return CameraSwitchOutcome.Failed(callback.message)
            is CameraSwitchCallback.Switched -> callback.front
        }
        val confirmedFront = CameraSwitchPolicy.resolve(expectedFront, reportedFront)
            ?: return CameraSwitchOutcome.Failed("Камера осталась в прежней позиции")
        // options трека — источник истины для следующих переключений и
        // restartTrack: без этого SDK считал бы текущей прежнюю камеру.
        track.options = track.options.copy(deviceId = targetDeviceId, position = targetPosition)
        return CameraSwitchOutcome.Switched(confirmedFront)
    }

    /**
     * Переключает capturer и ждёт настоящий колбэк WebRTC: onCameraSwitchDone
     * с isFrontFacing либо onCameraSwitchError/исключение — Failed.
     * Колбэк приходит с камерного потока — продолжение coroutine безопасно
     * возобновляется из любого потока.
     */
    private suspend fun switchCameraCapturer(
        capturer: CameraVideoCapturer,
        deviceId: String,
    ): CameraSwitchCallback = suspendCancellableCoroutine { continuation ->
        val handler = object : CameraVideoCapturer.CameraSwitchHandler {
            override fun onCameraSwitchDone(isFrontFacing: Boolean) {
                if (continuation.isActive) {
                    continuation.resume(CameraSwitchCallback.Switched(isFrontFacing))
                }
            }

            override fun onCameraSwitchError(errorDescription: String?) {
                if (continuation.isActive) {
                    continuation.resume(
                        CameraSwitchCallback.Failed(
                            "Камера вернула ошибку: ${errorDescription ?: "неизвестно"}",
                        ),
                    )
                }
            }
        }
        try {
            capturer.switchCamera(handler, deviceId)
        } catch (e: Throwable) {
            Log.w(TAG, "camera capturer switch threw", e)
            if (continuation.isActive) {
                continuation.resume(
                    CameraSwitchCallback.Failed("Камера не переключилась: ${e.message ?: e.javaClass.simpleName}"),
                )
            }
        }
    }

    fun setSpeakerEnabled(enabled: Boolean): Boolean {
        if (!started.get()) return false
        speakerEnabled = enabled
        applySpeakerRoute(enabled)
        LiveKitBridge.postFlag("speaker", enabled, callID)
        notifyState("connected")
        return true
    }

    /**
     * Ротация E2EE-ключа живого звонка (сменилась MLS-эпоха либо reconnect
     * после commit'а). Пересоздавать Room не нужно: новый ключ ставится в тот
     * же frame cryptor (key index 0, v1). false — ключ не принят/комната не
     * живёт; вызывающий call flow обязан завершить звонок, а не продолжать без
     * нового ключа (fail closed).
     *
     * На короткое время после смены в полёте остаются кадры старой эпохи: их
     * DECRYPTION_FAILED не считается терминальным ([e2eeRotationGrace]),
     * первое E2EEState.OK снимает окно.
     */
    fun setE2EEKey(e2eeKeyBase64URL: String): Boolean {
        val provider = e2eeKeyProvider ?: return false
        val raw = LiveKitE2EE.decodeKey(e2eeKeyBase64URL) ?: run {
            LiveKitBridge.postError("E2EE-ключ новой эпохи не декодируется", callID)
            return false
        }
        val material = raw.copyOf()
        val installed = try {
            provider.rtcKeyProvider.setSharedKey(LiveKitE2EE.KEY_INDEX, material)
        } catch (e: Throwable) {
            Log.w(TAG, "setE2EEKey failed", e)
            false
        } finally {
            material.fill(0)
            LiveKitE2EE.zeroize(raw)
        }
        if (!installed) {
            LiveKitBridge.postError("LiveKit SDK не принял E2EE-ключ новой эпохи", callID)
            return false
        }
        e2eeRotationGrace = true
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
        LiveKitBridge.postError(message ?: reason, callID)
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
            if (room !== current) return
            notifyState("connected", force = true)
            // AudioSwitch стартует вместе с Room: только теперь доступны
            // selectedAudioDevice и подписка на смену маршрута/фокуса.
            current.audioSwitchHandler?.registerAudioDeviceChangeListener(audioDeviceListener)
            current.audioSwitchHandler?.registerOnAudioFocusChangeListener(audioFocusListener)
            applySpeakerRoute(speakerEnabled)
            if (cfg.microphone) {
                val micOk = current.localParticipant.setMicrophoneEnabled(true)
                if (micOk) {
                    microphoneEnabled = true
                    LiveKitBridge.postFlag("microphone", true, callID)
                } else {
                    LiveKitBridge.postError("Не удалось включить микрофон", callID)
                }
            }
            if (cfg.video && cfg.camera) {
                val cameraOk = current.localParticipant.setCameraEnabled(true)
                if (cameraOk) {
                    cameraEnabled = true
                    LiveKitBridge.postFlag("camera", true, callID)
                    attachLocalPreview(current)
                } else {
                    LiveKitBridge.postError("Не удалось включить камеру", callID)
                }
            }
            notifyState("connected", force = true)
            listener?.onSessionChanged()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            if (room !== current) return
            Log.e(TAG, "connect failed: ${e.javaClass.simpleName}")
            fail("connect", "Не удалось подключиться к звонку")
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
                LiveKitBridge.postParticipants(room?.remoteParticipants?.size ?: 0, callID)
                listener?.onSessionChanged()
            }
            is RoomEvent.ParticipantDisconnected -> {
                LiveKitBridge.postParticipants(room?.remoteParticipants?.size ?: 0, callID)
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
                LiveKitBridge.postSpeaking(identities, callID)
            }
            is RoomEvent.TrackE2EEStateEvent -> applyE2EEState(event.state)
            is RoomEvent.FailedToConnect -> {
                val error = event.error
                finishSession("error", "Не удалось подключиться: ${error.message ?: error.javaClass.simpleName}")
            }
            else -> Unit
        }
    }

    /**
     * E2EE-подтверждение от frame cryptor. OK — первый живой признак, что
     * медиа реально шифруется; ошибки терминальны (fail closed): после
     * MISSING_KEY/ENCRYPTION_FAILED/DECRYPTION_FAILED участник либо не может
     * расшифровать собеседника, либо отправляет plaintext — продолжать нельзя.
     *
     * Исключение — окно сразу после смены MLS-ключа ([setE2EEKey]): там
     * DECRYPTION_FAILED означает лишь кадр старой эпохи, ещё летевший в сети.
     * Такое событие снимает «E2EE подтверждён» (честно для UI), но не рвёт
     * звонок; первое E2EEState.OK закрывает окно.
     */
    private fun applyE2EEState(state: E2EEState) {
        when (state) {
            E2EEState.OK -> {
                e2eeRotationGrace = false
                if (e2eeActive) return
                e2eeActive = true
                LiveKitBridge.postE2EE(true, callID)
                notifyState("connected", force = true)
            }
            E2EEState.DECRYPTION_FAILED -> {
                if (e2eeRotationGrace) {
                    // Кадры предыдущей эпохи: ждём новый OK, звонок не рвём.
                    e2eeActive = false
                    LiveKitBridge.postE2EE(false, callID)
                    return
                }
                e2eeActive = false
                LiveKitBridge.postE2EE(false, callID)
                finishSession("e2ee", "E2EE не активен (decryption_failed): звонок завершён")
            }
            E2EEState.MISSING_KEY,
            E2EEState.ENCRYPTION_FAILED,
            E2EEState.INTERNAL_ERROR,
            -> {
                e2eeActive = false
                LiveKitBridge.postE2EE(false, callID)
                finishSession("e2ee", "E2EE не активен (${state.name.lowercase()}): звонок завершён")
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
        LiveKitBridge.postRemoteVideo(true, name, callID)
        listener?.onSessionChanged()
    }

    private fun unbindRemoteVideo(track: VideoTrack? = null) {
        val current = remoteVideoTrack ?: return
        if (track != null && current !== track) return
        remoteRenderer?.let { renderer -> runCatching { current.removeRenderer(renderer) } }
        remoteVideoTrack = null
        LiveKitBridge.postRemoteVideo(false, null, callID)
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
        // Позиция трека — факт от SDK: на устройстве без фронтальной камеры
        // SDK мог открыть заднюю. Зеркало должно соответствовать факту.
        track.options.position?.let { frontCamera = it == CameraPosition.FRONT }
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
     * переключает уже активный маршрут. Фактический маршрут (включая
     * Bluetooth/наушники) приходит отдельным событием AudioSwitch.
     */
    private fun applySpeakerRoute(speaker: Boolean) {
        speakerEnabled = speaker
        val handler = room?.audioSwitchHandler
        if (handler != null) {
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
        // Пока AudioSwitch не выбрал устройство (или его нет), показываем
        // намерение: speaker/earpiece. Как только система выберет гарнитуру,
        // applyRouteFromDevice перезапишет маршрут фактом.
        applyRouteFromDevice(handler?.selectedAudioDevice)
    }

    /** Единственная точка записи фактического аудиомаршрута + событие в Swift. */
    private fun applyRouteFromDevice(device: AudioDevice?) {
        val next = when (device) {
            is AudioDevice.Speakerphone -> "speaker"
            is AudioDevice.Earpiece -> "earpiece"
            is AudioDevice.BluetoothHeadset -> "bluetooth"
            is AudioDevice.WiredHeadset -> "headphones"
            else -> if (speakerEnabled) "speaker" else "earpiece"
        }
        if (next == currentRoute) return
        currentRoute = next
        LiveKitBridge.postAudioRoute(next, callID)
    }

    private fun notifyState(next: String, force: Boolean = false) {
        val previous = LiveKitBridge.roomState()
        val active = started.get() && next != "disconnected" && next != "idle"
        if (force || previous != next) LiveKitBridge.postState(next, callID = callID)
        LiveKitBridge.updateSnapshot(
            next,
            active,
            microphoneEnabled,
            cameraEnabled,
            speakerEnabled,
            e2eeActive,
            room?.remoteParticipants?.size ?: 0,
        )
        listener?.onSessionChanged()
    }

    /**
     * Переотправляет текущее состояние в очередь событий: Activity зовёт это из
     * onStart после возврата из фона, чтобы Swift-адаптер (опрос) не пропустил
     * переход, пока его UI был на паузе.
     */
    fun syncStateToBridge() {
        if (!started.get()) return
        LiveKitBridge.postState(LiveKitBridge.roomState(), callID = callID)
        LiveKitBridge.postE2EE(LiveKitBridge.isE2EEActive(), callID)
        LiveKitBridge.postAudioRoute(currentRoute, callID)
    }

    private fun finishSession(reason: String, message: String?) {
        if (!ending.compareAndSet(false, true)) return
        val endedCallID = callID
        try {
            eventJob?.cancel()
            eventJob = null
            unbindRemoteVideo()
            releaseLocalPreview()
            remoteRenderer = null
            localRenderer = null
            // Слушатели AudioSwitch больше не нужны: маршрут/фокус умершего
            // звонка не должен приходить в Swift как событие нового звонка.
            room?.audioSwitchHandler?.unregisterAudioDeviceChangeListener(audioDeviceListener)
            room?.audioSwitchHandler?.unregisterOnAudioFocusChangeListener(audioFocusListener)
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
            // Ключ больше не нужен: провайдер отпускаем, Config-копию затираем.
            e2eeKeyProvider = null
            e2eeActive = false
            e2eeRotationGrace = false
            cameraSwitchInProgress = false
            config?.let { LiveKitE2EE.zeroize(it.e2eeKey) }
            started.set(false)
            connectStarted = false
            config = null
            scope = null
            appContext = null
            LiveKitBridge.updateSnapshot("disconnected", false, false, false, speakerEnabled, false, 0)
            LiveKitBridge.postState("disconnected", reason, message, endedCallID)
            LiveKitBridge.postEnded(reason, message, endedCallID)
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

    /** Исход настоящего переключения камеры. */
    private sealed class CameraSwitchOutcome {
        data class Switched(val front: Boolean) : CameraSwitchOutcome()
        data class Failed(val message: String) : CameraSwitchOutcome()
    }

    /** Ответ CameraSwitchHandler: успех со стороной камеры либо ошибка. */
    private sealed class CameraSwitchCallback {
        data class Switched(val front: Boolean) : CameraSwitchCallback()
        data class Failed(val message: String) : CameraSwitchCallback()
    }
}
