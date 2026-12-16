//
//  AndroidLiveKit.swift
//  NexusAndroid
//
//  Мост к Android-части звонков: официальный LiveKit Android SDK.
//
//  Swift в Fuse-режиме компилируется нативно и не может импортировать Kotlin
//  и android.view.*. Вся работа с Room, микрофоном, камерой, E2EE frame
//  cryptor'ом и SurfaceViewRenderer живёт в Kotlin (`LiveKitBridge`,
//  `LiveKitCallSession`, `LiveKitE2EE`, `LiveKitCallActivity`), а здесь —
//  тонкая обёртка через AnyDynamicObject: те же статические методы, что уже
//  используются для MediaBridge.
//
//  Экран звонка — отдельная Android Activity, потому что SwiftUI в Fuse не
//  умеет встраивать Android View (так же, как у кружков). Swift:
//    1. берёт url/token из `livekit` в ответе API (`APICallLiveKit`), call_id —
//       из `APICall.id`, а E2EE-ключ — из MLS-exporter'а
//       (`CryptoBridge.exportCallKey(groupId:callId:)`, общий NexusCore);
//    2. зовёт AndroidLiveKit.launchCall(...); без 32-байтного ключа запуск
//       возвращает false — незашифрованный fallback запрещён и на этом уровне;
//    3. пока экран открыт, забирает события `drainEvents()`/`pollEvents(...)`
//       и передаёт их в состояние звонка (`AndroidLiveKitCallClient`).
//
//  Никакой локальной HTTP-обвязки нет: обмен — статические вызовы и JSON
//  строки, как у MediaBridge.
//

import Foundation
import NexusCore
import NexusCallCore
#if os(Android)
import SkipFuse
#endif

/// Событие из Kotlin-части звонка. Поля опциональны: `type` говорит, какие из
/// них заполнены.
struct AndroidLiveKitEvent {
    /// state | error | microphone | camera | cameraSwitched | cameraSwitchFailed | speaker |
    /// audioRoute | audioFocus | participants | remoteVideo | speaking | e2ee |
    /// ended
    let type: String
    /// idle | connecting | connected | reconnecting | disconnected
    var state: String?
    /// user | remote | error | permission | connect | activity_closed |
    /// e2ee | e2ee_key_missing | bad_args | ...
    var reason: String?
    /// Для error/ended — текст ошибки; для cameraSwitchFailed — причина, по
    /// которой камера не переключилась (состояние и зеркало не меняются).
    var message: String?
    var enabled: Bool?
    /// Для cameraSwitched: true — фронтальная камера.
    var front: Bool?
    /// Для remoteVideo: появилось/пропало удалённое видео.
    /// Для e2ee: true — SDK подтвердил шифрование (E2EEState.OK), false — потерял.
    var active: Bool?
    /// Для audioRoute: speaker | earpiece | bluetooth | headphones — фактический
    /// маршрут звука из Kotlin AudioSwitch, а не последняя нажатая кнопка.
    var route: String?
    /// Для audioFocus: true — системный аудиофокус вернулся, false — звук
    /// приостановлен (GSM-звонок/другой плеер).
    var focused: Bool?
    var participant: String?
    /// Для participants: сколько удалённых участников в комнате.
    var remote: Int?
    /// Для speaking: кто говорит.
    var identities: [String]?
    /// Серверный id звонка, к которому относится событие. Пусто — событие
    /// уровня запуска (ошибка аргументов до открытия экрана).
    var callID: String?
}

enum AndroidLiveKit {
    #if os(Android)
    /// Статические методы `object LiveKitBridge`. Объект в JVM один, обёртка
    /// создаётся один раз.
    private static let bridge: AnyDynamicObject? =
        try? AnyDynamicObject(forStaticsOfClassName: "nexus.android.LiveKitBridge")
    #endif

    // MARK: - Доступность

    /// true, только если LiveKit-классы реально попали в APK (иначе Swift
    /// должен показать ошибку, а не «звонок идёт»).
    static func isAvailable() -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let value: Bool? = try? bridge.isAvailable()
        return value ?? false
        #else
        return false
        #endif
    }

    /// Прибитая версия io.livekit:livekit-android (2.32.0).
    static func sdkVersion() -> String {
        #if os(Android)
        guard let bridge else { return "" }
        let value: String? = try? bridge.sdkVersion()
        return value ?? ""
        #else
        return ""
        #endif
    }

    // MARK: - Жизненный цикл

    /// Открывает полноэкранный Android-экран звонка с настоящим LiveKit Room.
    ///
    /// Fail closed: без `callID` и без 32-байтного E2EE-ключа возвращает false
    /// и ставит в очередь `error` + `ended` — Kotlin-слой не создаст комнату
    /// без E2EE. Второго пути «позвонить без ключа» нет.
    ///
    /// - Parameters:
    ///   - url: `livekit.url` из ответа API (`wss://…/livekit`).
    ///   - token: `livekit.token` — короткоживущий JWT.
    ///   - callID: `APICall.id` — серверный id звонка (к нему привязан ключ).
    ///   - video: видеозвонок (камера и удалённое видео).
    ///   - microphone: включить микрофон сразу после подключения.
    ///   - camera: включить камеру сразу (имеет смысл только при video).
    ///   - displayName: имя собеседника для заголовка экрана.
    ///   - e2eeKeyBase64URL: MLS-ключ звонка в Base64URL без padding
    ///     (32 байта; см. `launchCall(..., e2eeKey: Data?)`).
    /// - Returns: false — запустить нельзя (нет контекста, пустые
    ///   url/token/callID, нет/битый E2EE-ключ, звонок уже идёт, LiveKit не в APK).
    static func launchCall(
        url: String,
        token: String,
        callID: String,
        video: Bool,
        microphone: Bool,
        camera: Bool,
        displayName: String,
        e2eeKeyBase64URL: String
    ) -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let ok: Bool? = try? bridge.launchCall(
            url,
            token,
            callID,
            video,
            microphone,
            camera,
            displayName,
            e2eeKeyBase64URL
        )
        return ok ?? false
        #else
        return false
        #endif
    }

    /// То же, что `launchCall(...e2eeKeyBase64URL:)`, но принимает сырые 32
    /// байта MLS-ключа и сам кодирует их в Base64URL (ASCII-транспорт через
    /// AnyDynamicObject/Intent). `nil`/не 32 байта — fail closed: false без
    /// попытки открыть экран. Ключ не логируется.
    static func launchCall(
        url: String,
        token: String,
        callID: String,
        video: Bool,
        microphone: Bool,
        camera: Bool,
        displayName: String,
        e2eeKey: Data?
    ) -> Bool {
        guard let e2eeKey, e2eeKey.count == AndroidLiveKitE2EE.keyBytes else { return false }
        var copy = e2eeKey
        defer { copy.resetBytes(in: 0..<copy.count) }
        let encoded = AndroidLiveKitE2EE.base64URL(copy)
        return launchCall(
            url: url,
            token: token,
            callID: callID,
            video: video,
            microphone: microphone,
            camera: camera,
            displayName: displayName,
            e2eeKeyBase64URL: encoded
        )
    }

    /// Единственная точка, где параметры берутся из серверного ответа:
    /// `url`/`token` — из `APICallLiveKit`, `callID` — из `APICall.id`.
    /// Ключ — из MLS-слоя (не из API: сервер его не видит).
    static func launchCall(
        livekit: APICallLiveKit,
        callID: String,
        kind: APICallKind,
        displayName: String,
        e2eeKey: Data?
    ) -> Bool {
        guard livekit.isUsable else { return false }
        return launchCall(
            url: livekit.url,
            token: livekit.token,
            callID: callID,
            video: kind == .video,
            microphone: true,
            camera: kind == .video,
            displayName: displayName,
            e2eeKey: e2eeKey
        )
    }

    /// Завершает звонок, если он идёт.
    static func endCall() -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let ok: Bool? = try? bridge.endCall()
        return ok ?? false
        #else
        return false
        #endif
    }

    // MARK: - Управление медиа

    static func setMicrophoneEnabled(_ enabled: Bool) -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let ok: Bool? = try? bridge.setMicrophoneEnabled(enabled)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func setCameraEnabled(_ enabled: Bool) -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let ok: Bool? = try? bridge.setCameraEnabled(enabled)
        return ok ?? false
        #else
        return false
        #endif
    }

    /// Принимает запрос на переключение камеры. true — запрос поставлен в
    /// очередь; настоящий результат придёт событием `cameraSwitched` или
    /// `cameraSwitchFailed`. false — активного звонка/комнаты нет.
    static func switchCamera() -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let ok: Bool? = try? bridge.switchCamera()
        return ok ?? false
        #else
        return false
        #endif
    }

    static func setSpeakerEnabled(_ enabled: Bool) -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let ok: Bool? = try? bridge.setSpeakerEnabled(enabled)
        return ok ?? false
        #else
        return false
        #endif
    }

    /// Ротация E2EE-ключа живого звонка (смена MLS-эпохи / reconnect после
    /// commit'а): новый Base64URL-ключ ставится в тот же frame cryptor, Room не
    /// пересоздаётся. false — ключ не принят: вызывающий call flow обязан
    /// завершить звонок (fail closed), продолжать со старым ключом нельзя.
    static func setE2EEKey(e2eeKeyBase64URL: String) -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let ok: Bool? = try? bridge.setE2EEKey(e2eeKeyBase64URL)
        return ok ?? false
        #else
        return false
        #endif
    }

    /// То же по сырым 32 байтам: кодирует в Base64URL (транспорт) и затирает
    /// локальную копию. nil/не 32 байта — false, ключ не передаётся.
    static func setE2EEKey(_ key: Data?) -> Bool {
        guard let key, key.count == AndroidLiveKitE2EE.keyBytes else { return false }
        var copy = key
        defer { copy.resetBytes(in: 0..<copy.count) }
        return setE2EEKey(e2eeKeyBase64URL: AndroidLiveKitE2EE.base64URL(copy))
    }

    static func isMicrophoneEnabled() -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let value: Bool? = try? bridge.isMicrophoneEnabled()
        return value ?? false
        #else
        return false
        #endif
    }

    static func isCameraEnabled() -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let value: Bool? = try? bridge.isCameraEnabled()
        return value ?? false
        #else
        return false
        #endif
    }

    static func isSpeakerEnabled() -> Bool {
        #if os(Android)
        guard let bridge else { return true }
        let value: Bool? = try? bridge.isSpeakerEnabled()
        return value ?? true
        #else
        return true
        #endif
    }

    /// Фактический маршрут звука из Kotlin AudioSwitch:
    /// speaker | earpiece | bluetooth | headphones ("" — маршрута ещё нет).
    /// Swift-слой переводит его в NXCallAudioRoute для общего call flow.
    static func audioRoute() -> String {
        #if os(Android)
        guard let bridge else { return "" }
        let value: String? = try? bridge.audioRoute()
        return value ?? ""
        #else
        return ""
        #endif
    }

    /// true только после E2EEState.OK от SDK. «Ключ передан» ≠ «E2EE работает».
    static func isE2EEActive() -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let value: Bool? = try? bridge.isE2EEActive()
        return value ?? false
        #else
        return false
        #endif
    }

    // MARK: - Состояние

    /// idle | connecting | connected | reconnecting | disconnected
    static func roomState() -> String {
        #if os(Android)
        guard let bridge else { return "idle" }
        let value: String? = try? bridge.roomState()
        return value ?? "idle"
        #else
        return "idle"
        #endif
    }

    static func isCallActive() -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let value: Bool? = try? bridge.isCallActive()
        return value ?? false
        #else
        return false
        #endif
    }

    static func remoteParticipants() -> Int {
        #if os(Android)
        guard let bridge else { return 0 }
        let value: Int? = try? bridge.remoteParticipants()
        return value ?? 0
        #else
        return 0
        #endif
    }

    // MARK: - События

    /// Забирает накопившиеся события. Пустой массив — ничего не произошло.
    static func drainEvents() -> [AndroidLiveKitEvent] {
        #if os(Android)
        guard let bridge else { return [] }
        let raw: String? = try? bridge.takeEvents()
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return [] }
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list.map { item in
            AndroidLiveKitEvent(
                type: item["type"] as? String ?? "",
                state: item["state"] as? String,
                reason: item["reason"] as? String,
                message: item["message"] as? String,
                enabled: item["enabled"] as? Bool,
                front: item["front"] as? Bool,
                active: item["active"] as? Bool,
                route: item["route"] as? String,
                focused: item["focused"] as? Bool,
                participant: item["participant"] as? String,
                remote: item["remote"] as? Int,
                identities: item["identities"] as? [String],
                callID: item["callID"] as? String
            )
        }
        #else
        return []
        #endif
    }

    /// Опрашивает события, пока `handler` не вернёт true или не выйдет время.
    /// Опрос, а не колбэк: Swift-замыкание нельзя передать в Kotlin через
    /// AnyDynamicObject, а экран звонка — отдельная Activity, которая не может
    /// вернуть управление в Swift напрямую.
    static func pollEvents(seconds: Double, handler: @escaping ([AndroidLiveKitEvent]) -> Bool) {
        #if os(Android)
        Task { @MainActor in
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                let events = drainEvents()
                if !events.isEmpty, handler(events) { return }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        #endif
    }
}

/// Кодирование E2EE-ключа для транспорта Swift → Kotlin.
///
/// Контракт (совпадает с `LiveKitE2EE.kt` и iOS-адаптером LiveKit SDK):
///  - ключ — сырые 32 байта MLS-exporter'а; кодируется в Base64URL без padding
///    только чтобы безопасно пройти через AnyDynamicObject и Intent extras;
///  - в LiveKit SDK обеих платформ попадают одни и те же 32 байта;
///  - ключ не логируется, не попадает в UI и строковые описания.
enum AndroidLiveKitE2EE {
    static let keyBytes = 32

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
