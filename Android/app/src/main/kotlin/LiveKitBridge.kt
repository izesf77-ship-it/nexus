package nexus.android

import android.content.Context
import android.content.Intent
import android.util.Log

/**
 * Android-часть медиаканала звонков (LiveKit Android SDK).
 *
 * Swift в Fuse-режиме не может импортировать Kotlin-классы напрямую и не
 * умеет встраивать android.view.View в SwiftUI. Поэтому граница такая же, как
 * у MediaBridge: Kotlin делает всю работу с android.*, а Swift зовёт статические
 * методы этого объекта через AnyDynamicObject(SkipFuse).
 *
 * Экран звонка — отдельная Activity ([LiveKitCallActivity]): SurfaceViewRenderer
 * с удалённым и локальным видео живёт в обычной Android-иерархии View, как и
 * запись кружков. Swift запускает её Intent'ом и забирает события опросом;
 * никакого локального HTTP-сервера и никакой конвертации приложения в Skip Lite.
 *
 * Контракт с Swift (все методы — статические, без экземпляров):
 *  - launchCall(url, token, video, microphone, camera, displayName) -> Boolean
 *  - endCall() -> Boolean
 *  - setMicrophoneEnabled(Boolean) / setCameraEnabled(Boolean) / switchCamera()
 *  - setSpeakerEnabled(Boolean)
 *  - isMicrophoneEnabled() / isCameraEnabled() / isSpeakerEnabled()
 *  - roomState() -> "idle" | "connecting" | "connected" | "reconnecting" | "disconnected"
 *  - isCallActive() -> Boolean
 *  - takeEvents() -> JSON-массив событий (пустая строка — событий нет)
 *  - sdkVersion() -> прибитая версия io.livekit:livekit-android
 *
 * Почему события опросом, а не колбэком: Swift-замыкание нельзя передать в
 * Kotlin через AnyDynamicObject, а Callback-интерфейсы LiveKit живут в JVM.
 * Тот же приём уже используется MediaBridge.takeEvents().
 */
object LiveKitBridge {
    private const val TAG = "NexusLiveKitBridge"

    /** Версия io.livekit:livekit-android, прибитая в Android/app/build.gradle.kts. */
    const val SDK_VERSION = "2.32.0"

    /** Полное имя Kotlin-Activity: Swift не знает Kotlin-типов, только строки. */
    const val CALL_ACTIVITY_CLASS = "nexus.android.LiveKitCallActivity"

    @Volatile
    private var appContext: Context? = null

    private val events = ArrayList<String>()
    private val eventsLock = Any()

    @Volatile
    private var state: String = "idle"

    @Volatile
    private var callActive: Boolean = false

    @Volatile
    private var microphoneEnabled: Boolean = false

    @Volatile
    private var cameraEnabled: Boolean = false

    @Volatile
    private var speakerEnabled: Boolean = true

    @Volatile
    private var remoteParticipantCount: Int = 0

    /**
     * Вызывается из AndroidAppMain.onCreate: без application context нельзя
     * запустить Activity звонка из нативного Swift (там нет объекта Activity).
     */
    @JvmStatic
    fun attach(ctx: Context) {
        appContext = ctx.applicationContext
    }

    /** Прибитая версия SDK — для экрана настроек и логов, без рефлексии. */
    @JvmStatic
    fun sdkVersion(): String = SDK_VERSION

    /**
     * Честная проверка, что LiveKit реально попал в APK: если Maven-зависимость
     * не подключилась, класс не найдётся и Swift покажет ошибку, а не «звонок
     * идёт».
     */
    @JvmStatic
    fun isAvailable(): Boolean = try {
        Class.forName("io.livekit.android.LiveKit")
        true
    } catch (e: Throwable) {
        Log.w(TAG, "LiveKit classes are not packaged: ${e.message}")
        false
    }

    /**
     * Открывает полноэкранный экран звонка. false — запустить нельзя (нет
     * контекста, пустой url/token или звонок уже идёт).
     *
     * @param camera стартовать ли с включённой камерой (имеет смысл только при video=true)
     */
    @JvmStatic
    fun launchCall(
        url: String,
        token: String,
        video: Boolean,
        microphone: Boolean,
        camera: Boolean,
        displayName: String,
    ): Boolean {
        if (url.isBlank() || token.isBlank()) {
            postError("LiveKit url/token пусты")
            return false
        }
        if (callActive) {
            postError("Звонок уже идёт")
            return false
        }
        if (!isAvailable()) {
            postError("LiveKit Android SDK не подключён к этой сборке")
            return false
        }
        val ctx = appContext
        if (ctx == null) {
            postError("Android-контекст ещё не готов")
            return false
        }
        val intent = Intent().apply {
            setClassName(ctx.packageName, CALL_ACTIVITY_CLASS)
            putExtra(LiveKitCallActivity.EXTRA_URL, url)
            putExtra(LiveKitCallActivity.EXTRA_TOKEN, token)
            putExtra(LiveKitCallActivity.EXTRA_VIDEO, video)
            putExtra(LiveKitCallActivity.EXTRA_MICROPHONE, microphone)
            putExtra(LiveKitCallActivity.EXTRA_CAMERA, camera)
            putExtra(LiveKitCallActivity.EXTRA_DISPLAY_NAME, displayName)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            ctx.startActivity(intent)
            true
        } catch (e: Exception) {
            postError("Не удалось открыть экран звонка: ${e.message}")
            false
        }
    }

    /** Завершает звонок, если он идёт. false — активного звонка нет. */
    @JvmStatic
    fun endCall(): Boolean = LiveKitCallSession.hangup("remote")

    @JvmStatic
    fun setMicrophoneEnabled(enabled: Boolean): Boolean = LiveKitCallSession.setMicrophoneEnabled(enabled)

    @JvmStatic
    fun setCameraEnabled(enabled: Boolean): Boolean = LiveKitCallSession.setCameraEnabled(enabled)

    @JvmStatic
    fun switchCamera(): Boolean = LiveKitCallSession.switchCamera()

    @JvmStatic
    fun setSpeakerEnabled(enabled: Boolean): Boolean = LiveKitCallSession.setSpeakerEnabled(enabled)

    @JvmStatic
    fun isMicrophoneEnabled(): Boolean = microphoneEnabled

    @JvmStatic
    fun isCameraEnabled(): Boolean = cameraEnabled

    @JvmStatic
    fun isSpeakerEnabled(): Boolean = speakerEnabled

    @JvmStatic
    fun roomState(): String = state

    @JvmStatic
    fun isCallActive(): Boolean = callActive

    @JvmStatic
    fun remoteParticipants(): Int = remoteParticipantCount

    /**
     * Забирает накопившиеся события одним JSON-массивом. Пустая строка —
     * событий нет. Swift разбирает его через JSONSerialization.
     */
    @JvmStatic
    fun takeEvents(): String {
        synchronized(eventsLock) {
            if (events.isEmpty()) return ""
            val copy = events.joinToString(prefix = "[", postfix = "]", separator = ",")
            events.clear()
            return copy
        }
    }

    // ------------------------------------------------------------- internal

    internal fun postEvent(json: String) {
        synchronized(eventsLock) {
            // Экран Swift может быть на паузе; без потолка очередь съела бы память.
            if (events.size >= 256) events.removeAt(0)
            events.add(json)
        }
    }

    internal fun postError(message: String) {
        Log.w(TAG, "error: $message")
        postEvent("{\"type\":\"error\",\"message\":${jsonQuote(message)}}")
    }

    internal fun postState(next: String, reason: String? = null, message: String? = null) {
        state = next
        val payload = StringBuilder("{\"type\":\"state\",\"state\":")
        payload.append(jsonQuote(next))
        if (reason != null) payload.append(",\"reason\":").append(jsonQuote(reason))
        if (message != null) payload.append(",\"message\":").append(jsonQuote(message))
        payload.append('}')
        postEvent(payload.toString())
    }

    internal fun postFlag(kind: String, enabled: Boolean) {
        when (kind) {
            "microphone" -> microphoneEnabled = enabled
            "camera" -> cameraEnabled = enabled
            "speaker" -> speakerEnabled = enabled
        }
        postEvent("{\"type\":${jsonQuote(kind)},\"enabled\":$enabled}")
    }

    internal fun postCameraSwitched(front: Boolean) {
        postEvent("{\"type\":\"cameraSwitched\",\"front\":$front}")
    }

    internal fun postParticipants(count: Int) {
        remoteParticipantCount = count
        postEvent("{\"type\":\"participants\",\"remote\":$count}")
    }

    internal fun postRemoteVideo(active: Boolean, participant: String?) {
        val payload = StringBuilder("{\"type\":\"remoteVideo\",\"active\":").append(active)
        if (participant != null) payload.append(",\"participant\":").append(jsonQuote(participant))
        payload.append('}')
        postEvent(payload.toString())
    }

    internal fun postSpeaking(identities: List<String>) {
        val list = identities.joinToString(prefix = "[", postfix = "]", separator = ",") { jsonQuote(it) }
        postEvent("{\"type\":\"speaking\",\"identities\":$list}")
    }

    internal fun postEnded(reason: String, message: String?) {
        val payload = StringBuilder("{\"type\":\"ended\",\"reason\":").append(jsonQuote(reason))
        if (message != null) payload.append(",\"message\":").append(jsonQuote(message))
        payload.append('}')
        postEvent(payload.toString())
    }

    /** Снимок состояния для Swift: Activity не нужна, значения уже в статике. */
    internal fun updateSnapshot(
        nextState: String,
        active: Boolean,
        microphone: Boolean,
        camera: Boolean,
        speaker: Boolean,
        participants: Int,
    ) {
        state = nextState
        callActive = active
        microphoneEnabled = microphone
        cameraEnabled = camera
        speakerEnabled = speaker
        remoteParticipantCount = participants
    }

    internal fun resetToIdle() {
        state = "idle"
        callActive = false
        microphoneEnabled = false
        cameraEnabled = false
        speakerEnabled = true
        remoteParticipantCount = 0
    }

    internal fun jsonQuote(value: String): String {
        val escaped = value
            .replace("\\", "\\\\")
            .replace("\"", "\\\"")
            .replace("\n", "\\n")
            .replace("\r", "\\r")
            .replace("\t", "\\t")
        return "\"$escaped\""
    }
}
