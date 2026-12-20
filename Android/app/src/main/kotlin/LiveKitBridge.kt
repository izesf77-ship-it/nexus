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
 *  - launchCall(url, token, callID, video, microphone, camera, displayName,
 *               e2eeKeyBase64URL) -> Boolean
 *  - endCall() -> Boolean
 *  - setMicrophoneEnabled(Boolean) / setCameraEnabled(Boolean) / switchCamera()
 *  - setSpeakerEnabled(Boolean)
 *  - isMicrophoneEnabled() / isCameraEnabled() / isSpeakerEnabled() / isE2EEActive()
 *  - roomState() -> "idle" | "connecting" | "connected" | "reconnecting" | "disconnected"
 *  - isCallActive() -> Boolean
 *  - takeEvents() -> JSON-массив событий (пустая строка — событий нет)
 *  - sdkVersion() -> прибитая версия io.livekit:livekit-android
 *
 * События переключения камеры: `cameraSwitched` (front=true — фронтальная)
 * приходит только после подтверждённого CameraSwitchHandler'onCameraSwitchDone;
 * `cameraSwitchFailed` (message) — когда камеры нужной позиции нет, камера
 * выключена или capturer вернул ошибку. До одного из этих событий Swift-слой
 * не имеет права менять зеркало/состояние камеры.
 *
 * E2EE обязателен: `e2eeKeyBase64URL` — Base64URL(no padding) 32-байтного
 * MLS-ключа звонка (docs/calls/E2EE.md), `callID` — серверный id звонка, к
 * которому ключ привязан. Без ключа/без callID launchCall возвращает false и
 * ставит в очередь `error` + `ended(reason=e2ee_key_missing|bad_args)`: откат
 * в незашифрованную комнату запрещён, поэтому второго, «простого» пути нет.
 *
 * Почему события опросом, а не колбэком: Swift-замыкание нельзя передать в
 * Kotlin через AnyDynamicObject, а Callback-интерфейсы LiveKit живут в JVM.
 * Тот же приём уже используется MediaBridge.takeEvents().
 */
class LiveKitBridge private constructor() {
    // Skip Reflector uses companionObjectInstance for Swift static calls.
    companion object {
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

        @Volatile
        private var e2eeActive: Boolean = false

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
         * контекста, пустой url/token/callID, нет E2EE-ключа, звонок уже идёт).
         *
         * Fail closed: без E2EE-ключа и call_id звонок не начинается вообще. Экран
         * звонка создаёт комнату только с E2EE-опциями ([LiveKitE2EE]), поэтому
         * «незашифрованный fallback» здесь отсутствует и на уровне API.
         *
         * @param callID серверный id звонка: к нему привязан MLS-ключ, он же едет в
         *   каждом событии, чтобы Swift-адаптер отбрасывал события чужого звонка.
         * @param e2eeKeyBase64URL Base64URL (no padding) 32-байтного MLS-ключа.
         * @param camera стартовать ли с включённой камерой (имеет смысл только при video=true)
         */
        @JvmStatic
        fun launchCall(
            url: String,
            token: String,
            callID: String,
            video: Boolean,
            microphone: Boolean,
            camera: Boolean,
            displayName: String,
            e2eeKeyBase64URL: String,
        ): Boolean {
            if (!LiveKitE2EE.validateCallID(callID)) {
                postError("Не передан call_id звонка — E2EE-ключ не к чему привязать")
                postEnded("bad_args", "Не передан call_id звонка")
                return false
            }
            if (e2eeKeyBase64URL.isBlank()) {
                // Fail closed: незашифрованный звонок не является допустимым режимом.
                postError("E2EE-ключ звонка недоступен: незашифрованный звонок запрещён", callID)
                postEnded("e2ee_key_missing", "E2EE-ключ звонка недоступен", callID)
                return false
            }
            // Проверяем ключ до запуска Activity, чтобы не открывать экран, который
            // всё равно обязан закрыться. Декодированную копию сразу затираем.
            val probe = LiveKitE2EE.decodeKey(e2eeKeyBase64URL)
            val keyOk = LiveKitE2EE.isUsableKey(probe)
            LiveKitE2EE.zeroize(probe)
            if (!keyOk) {
                postError("E2EE-ключ звонка повреждён: нужны 32 байта в Base64URL", callID)
                postEnded("e2ee_key_missing", "E2EE-ключ звонка повреждён", callID)
                return false
            }
            if (url.isBlank() || token.isBlank()) {
                postError("LiveKit url/token пусты", callID)
                postEnded("bad_args", "Не переданы url/token LiveKit", callID)
                return false
            }
            if (callActive) {
                postError("Звонок уже идёт")
                return false
            }
            if (!isAvailable()) {
                postError("LiveKit Android SDK не подключён к этой сборке", callID)
                postEnded("sdk_unavailable", "LiveKit Android SDK не подключён к сборке", callID)
                return false
            }
            val ctx = appContext
            if (ctx == null) {
                postError("Android-контекст ещё не готов", callID)
                postEnded("no_context", "Android-контекст ещё не готов", callID)
                return false
            }
            val intent = Intent().apply {
                setClassName(ctx.packageName, CALL_ACTIVITY_CLASS)
                putExtra(LiveKitCallActivity.EXTRA_URL, url)
                putExtra(LiveKitCallActivity.EXTRA_TOKEN, token)
                putExtra(LiveKitCallActivity.EXTRA_CALL_ID, callID)
                putExtra(LiveKitCallActivity.EXTRA_E2EE_KEY, e2eeKeyBase64URL)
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
                postError("Не удалось открыть экран звонка: ${e.message}", callID)
                postEnded("activity_launch", "Не удалось открыть экран звонка: ${e.message}", callID)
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

        /**
         * Ротация E2EE-ключа живого звонка (смена MLS-эпохи/reconnect): новый
         * Base64URL-ключ ставится в тот же frame cryptor без пересоздания Room.
         * false — ключ не принят; вызывающий call flow обязан завершить звонок
         * (fail closed), а не продолжать со старым ключом.
         */
        @JvmStatic
        fun setE2EEKey(e2eeKeyBase64URL: String): Boolean = LiveKitCallSession.setE2EEKey(e2eeKeyBase64URL)

        @JvmStatic
        fun isMicrophoneEnabled(): Boolean = microphoneEnabled

        @JvmStatic
        fun isCameraEnabled(): Boolean = cameraEnabled

        @JvmStatic
        fun isSpeakerEnabled(): Boolean = speakerEnabled

        /**
         * Фактический маршрут звука: speaker | earpiece | bluetooth | headphones.
         * Swift-слой переводит его в NXCallAudioRoute для общего call flow, поэтому
         * UI показывает устройство вывода, а не последнюю нажатую кнопку.
         */
        @JvmStatic
        fun audioRoute(): String = LiveKitCallSession.audioRoute()

        /**
         * true только после того, как SDK подтвердил E2EEState.OK для живого трека.
         * «Ключ передан» ≠ «медиа шифруется» — UI/состояние звонка не должны
         * считать звонок E2EE по факту наличия ключа.
         */
        @JvmStatic
        fun isE2EEActive(): Boolean = e2eeActive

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

        internal fun postError(message: String, callID: String? = null) {
            Log.w(TAG, "error: $message")
            val payload = StringBuilder("{\"type\":\"error\",\"message\":")
            payload.append(jsonQuote(message))
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        internal fun postState(
            next: String,
            reason: String? = null,
            message: String? = null,
            callID: String? = null,
        ) {
            state = next
            val payload = StringBuilder("{\"type\":\"state\",\"state\":")
            payload.append(jsonQuote(next))
            if (reason != null) payload.append(",\"reason\":").append(jsonQuote(reason))
            if (message != null) payload.append(",\"message\":").append(jsonQuote(message))
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        internal fun postFlag(kind: String, enabled: Boolean, callID: String? = null) {
            when (kind) {
                "microphone" -> microphoneEnabled = enabled
                "camera" -> cameraEnabled = enabled
                "speaker" -> speakerEnabled = enabled
            }
            val payload = StringBuilder("{\"type\":").append(jsonQuote(kind)).append(",\"enabled\":").append(enabled)
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        internal fun postCameraSwitched(front: Boolean, callID: String? = null) {
            val payload = StringBuilder("{\"type\":\"cameraSwitched\",\"front\":").append(front)
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        /**
         * Переключение камеры не состоялось (камера выключена, второй камеры нет,
         * capturer вернул ошибку или не ответил). Состояние звонка/зеркало не
         * меняются; Swift-слой получает настоящую причину, а не молчаливый успех.
         */
        internal fun postCameraSwitchFailed(message: String, callID: String? = null) {
            Log.w(TAG, "camera switch failed: $message")
            val payload = StringBuilder("{\"type\":\"cameraSwitchFailed\",\"message\":")
                .append(jsonQuote(message))
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        /**
         * Фактический маршрут звука (AudioSwitch): speaker/earpiece/bluetooth/
         * headphones. Общий NXCallService обновляет по нему audioRoute сессии,
         * поэтому Bluetooth-гарнитура в UI — это факт системы, а не кнопка.
         */
        internal fun postAudioRoute(route: String, callID: String? = null) {
            val payload = StringBuilder("{\"type\":\"audioRoute\",\"route\":").append(jsonQuote(route))
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        /**
         * Системный аудиофокус: false — звук приостановлен (GSM-звонок/другой
         * плеер), true — вернулся. Swift-слой переводит это в
         * NXCallAudioInterruption, и общий сервис глушит микрофон на время.
         */
        internal fun postAudioFocus(focused: Boolean, callID: String? = null) {
            val payload = StringBuilder("{\"type\":\"audioFocus\",\"focused\":").append(focused)
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        internal fun postParticipants(count: Int, callID: String? = null) {
            remoteParticipantCount = count
            val payload = StringBuilder("{\"type\":\"participants\",\"remote\":").append(count)
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        internal fun postRemoteVideo(active: Boolean, participant: String?, callID: String? = null) {
            val payload = StringBuilder("{\"type\":\"remoteVideo\",\"active\":").append(active)
            if (participant != null) payload.append(",\"participant\":").append(jsonQuote(participant))
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        internal fun postSpeaking(identities: List<String>, callID: String? = null) {
            val list = identities.joinToString(prefix = "[", postfix = "]", separator = ",") { jsonQuote(it) }
            val payload = StringBuilder("{\"type\":\"speaking\",\"identities\":").append(list)
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        internal fun postEnded(reason: String, message: String?, callID: String? = null) {
            val payload = StringBuilder("{\"type\":\"ended\",\"reason\":").append(jsonQuote(reason))
            if (message != null) payload.append(",\"message\":").append(jsonQuote(message))
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
            payload.append('}')
            postEvent(payload.toString())
        }

        /**
         * E2EE-состояние от SDK (TrackE2EEStateEvent). active=true выставляется
         * только по E2EEState.OK; при потере/ошибке — false, и звонок обязан
         * завершиться на стороне сессии (fail closed), а не продолжать в plaintext.
         */
        internal fun postE2EE(active: Boolean, callID: String? = null) {
            e2eeActive = active
            val payload = StringBuilder("{\"type\":\"e2ee\",\"active\":").append(active)
            if (!callID.isNullOrBlank()) payload.append(",\"callID\":").append(jsonQuote(callID))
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
            e2ee: Boolean,
            participants: Int,
        ) {
            state = nextState
            callActive = active
            microphoneEnabled = microphone
            cameraEnabled = camera
            speakerEnabled = speaker
            e2eeActive = e2ee
            remoteParticipantCount = participants
        }

        internal fun resetToIdle() {
            state = "idle"
            callActive = false
            microphoneEnabled = false
            cameraEnabled = false
            speakerEnabled = true
            e2eeActive = false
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
}
