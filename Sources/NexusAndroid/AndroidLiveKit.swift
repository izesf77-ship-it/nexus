//
//  AndroidLiveKit.swift
//  NexusAndroid
//
//  Мост к Android-части звонков: официальный LiveKit Android SDK.
//
//  Swift в Fuse-режиме компилируется нативно и не может импортировать Kotlin
//  и android.view.*. Вся работа с Room, микрофоном, камерой и
//  SurfaceViewRenderer живёт в Kotlin (`LiveKitBridge`, `LiveKitCallSession`,
//  `LiveKitCallActivity`), а здесь — тонкая обёртка через AnyDynamicObject:
//  те же статические методы, что уже используются для MediaBridge.
//
//  Экран звонка — отдельная Android Activity, потому что SwiftUI в Fuse не
//  умеет встраивать Android View (так же, как у кружков). Swift:
//    1. берёт url/token из `livekit` в ответе API (`APICallLiveKit`);
//    2. зовёт AndroidLiveKit.launchCall(...);
//    3. опрашивает AndroidLiveKit.drainEvents()/pollEvents(...), пока экран
//       звонка открыт, и показывает состояние/ошибку в SwiftUI.
//
//  Никакой локальной HTTP-обвязки нет: обмен — статические вызовы и JSON
//  строки, как у MediaBridge.
//

import Foundation
#if os(Android)
import SkipFuse
#endif

/// Событие из Kotlin-части звонка. Поля опциональны: `type` говорит, какие из
/// них заполнены.
struct AndroidLiveKitEvent {
    /// state | error | microphone | camera | cameraSwitched | speaker |
    /// participants | remoteVideo | speaking | ended
    let type: String
    /// idle | connecting | connected | reconnecting | disconnected
    var state: String?
    /// user | remote | error | permission | connect | activity_closed | ...
    var reason: String?
    var message: String?
    var enabled: Bool?
    /// Для cameraSwitched: true — фронтальная камера.
    var front: Bool?
    /// Для remoteVideo: появилось/пропало удалённое видео.
    var active: Bool?
    var participant: String?
    /// Для participants: сколько удалённых участников в комнате.
    var remote: Int?
    /// Для speaking: кто говорит.
    var identities: [String]?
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

    /// Открывает полноэкранный Android-экран звонка.
    /// - Parameters:
    ///   - url: `livekit.url` из ответа API (`wss://…/livekit`).
    ///   - token: `livekit.token` — короткоживущий JWT.
    ///   - video: видеозвонок (камера и удалённое видео).
    ///   - microphone: включить микрофон сразу после подключения.
    ///   - camera: включить камеру сразу (имеет смысл только при video).
    ///   - displayName: имя собеседника для заголовка экрана.
    /// - Returns: false — запустить нельзя (нет контекста, пустой url/token,
    ///   звонок уже идёт, LiveKit не в APK).
    static func launchCall(
        url: String,
        token: String,
        video: Bool,
        microphone: Bool,
        camera: Bool,
        displayName: String
    ) -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let ok: Bool? = try? bridge.launchCall(url, token, video, microphone, camera, displayName)
        return ok ?? false
        #else
        return false
        #endif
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
        guard let bridge else { return false }
        let value: Bool? = try? bridge.isSpeakerEnabled()
        return value ?? true
        #else
        return true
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
                participant: item["participant"] as? String,
                remote: item["remote"] as? Int,
                identities: item["identities"] as? [String]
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
