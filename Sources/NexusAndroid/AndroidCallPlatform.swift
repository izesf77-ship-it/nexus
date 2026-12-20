//
//  AndroidCallPlatform.swift
//  NexusAndroid
//
//  Android-сборка платформенных зависимостей общего ядра звонка
//  (ios/Nexus/CallsCore/NXCallPlatform.swift, SwiftPM target NexusCallCore).
//
//  Здесь только связывание, без второго состояния звонка:
//    * NXCallMediaClient            ← AndroidLiveKitCallClient(callID:)
//      (настоящий Kotlin LiveKit Room + Activity; см. отдельный файл);
//    * NXCallPlatformAudio          ← AndroidCallAudio (Kotlin AudioSwitch:
//      speaker/earpiece/Bluetooth, системный аудиофокус → прерывание);
//    * NXCallPlatformNotifications  ← AndroidCallNotifications (системного
//      экрана звонка нет: reportIncoming/Outgoing честно возвращают false,
//      звонок идёт внутри приложения. Активный звонок уже держит foreground-
//      сервис `LiveKitCallService` из Kotlin Activity. Lifecycle observer —
//      единственная живая часть: возврат из фона перепроверяет звонок по REST);
//    * NXCallPlatformHaptics        ← AndroidCallHaptics, с учётом настроек
//      приложения и системы;
//    * callKeySender                ← `Session.sendCallKeyEnvelope`: NXEK-конверт
//      MLS-ключа уходит собеседнику MLS-сообщением в чат звонка (ключ на сервере
//      не появляется; см. docs/calls/E2EE.md §5.1/§7.4). Статические хуки
//      MLSChat.callKeyEnvelopeHandler/mlsEpochChangedHandler ставит сам
//      NXCallService.attach, Android их не регистрирует.
//
//  Push/lifecycle/фон по умолчанию no-op в протоколе; Android-звонок живёт в
//  foreground service/Activity, поэтому Java-уведомления о входящем звонке
//  здесь не изобретаются: без FCM входящий звонок приходит по WS, пока процесс
//  жив, и показывается внутри приложения (NXCallScreen).
//

import Foundation
import NexusCore
import NexusCallCore

// MARK: - Аудио

/// Аудиосистема Android-звонка. Категорию/маршрут настраивает LiveKit в
/// Activity после runtime-разрешений; Swift-слой только передаёт намерение
/// (speaker/earpiece), получает фактический маршрут из Kotlin AudioSwitch и
/// переводит системный аудиофокус в NXCallAudioInterruption.
@MainActor
final class AndroidCallAudio: NXCallPlatformAudio {
    static let shared = AndroidCallAudio()

    private(set) var isMediaAudioReady = false
    var onRouteChange: (@MainActor (NXCallAudioRoute) -> Void)?
    var onInterruption: (@MainActor (NXCallAudioInterruption) -> Void)?

    private var lastPublishedRoute: NXCallAudioRoute = .unknown

    /// Настройка категории до отчёта системного экрана. На Android системного
    /// экрана нет, а аудиорежим включает LiveKit уже в Activity, поэтому до
    /// неё активировать нечего.
    func prepareForCall(isVideo: Bool) {}

    /// Ручная активация (Android-путь без CallKit). Медиа-движок поднимает
    /// Kotlin Activity; здесь проверяем только, что SDK вообще упакован, чтобы
    /// звонок провалился с честной причиной, а не висел в «Соединяем…».
    func activateForMedia(isVideo: Bool) throws {
        guard AndroidLiveKit.isAvailable() else {
            throw NXCallMediaCapabilityError.unsupported("LiveKit Android SDK (аудио звонка)")
        }
        isMediaAudioReady = true
    }

    /// Освобождать нечего: аудиосессию закрывает Activity/Room при disconnect.
    func deactivateForMedia() {
        isMediaAudioReady = false
    }

    /// Фактический маршрут из Kotlin AudioSwitch (speaker/earpiece/Bluetooth/
    /// наушники), а не последняя нажатая кнопка.
    func refreshRoute() -> NXCallAudioRoute {
        Self.route(from: AndroidLiveKit.audioRoute())
    }

    /// Переключение dynamic/earpiece. Кнопка «Динамик» в shared UI — то же
    /// действие, что и в родном экране Android; результат читаем из Kotlin
    /// события `audioRoute`, чтобы UI не разошёлся с фактом.
    func setSpeaker(enabled: Bool) throws -> NXCallAudioRoute {
        guard AndroidLiveKit.setSpeakerEnabled(enabled) else {
            throw NXCallMediaCapabilityError.unsupported("переключение динамика Android-звонка")
        }
        let route: NXCallAudioRoute = enabled
            ? .speaker
            : Self.route(from: AndroidLiveKit.audioRoute())
        publish(route)
        return route
    }

    /// Событие из Kotlin: фактический маршрут сменился (AudioSwitch выбрал
    /// Bluetooth/наушники/динамик). Сервис обновляет audioRoute сессии.
    func publish(_ route: NXCallAudioRoute) {
        guard route != .unknown, route != lastPublishedRoute else { return }
        lastPublishedRoute = route
        onRouteChange?(route)
    }

    /// Событие из Kotlin: системный аудиофокус пришёл/ушёл. NXCallService на
    /// время прерывания глушит микрофон и честно пишет об этом в UI.
    func publishInterruption(_ event: NXCallAudioInterruption) {
        onInterruption?(event)
    }

    /// Строка маршрута из Kotlin (`LiveKitBridge.audioRoute()`) → общий enum.
    /// Незнакомый/пустой маршрут — `.unknown`, а не выдуманный динамик.
    static func route(from raw: String) -> NXCallAudioRoute {
        switch raw.lowercased() {
        case "speaker", "speakerphone": return .speaker
        case "earpiece", "receiver": return .receiver
        case "bluetooth", "bluetooth_headset": return .bluetooth
        case "headphones", "wired", "wired_headset": return .headphones
        case "car", "car_audio": return .carAudio
        default: return .unknown
        }
    }
}

// MARK: - Системный экран / уведомления / жизненный цикл

/// Системной поверхности звонка на Android нет: звонок показывается внутри
/// приложения (`NXCallScreen`), а активный разговор держит foreground-сервис
/// Kotlin. Поэтому все report* — «недоступно» (false), и общий сервис ведёт
/// звонок ручной активацией аудио, не ожидая окна CallKit.
///
/// Живым остаётся lifecycle observer: возврат из фона перепроверяет звонок по
/// REST (WS-события, пока процесс спал, могли потеряться). Колбэк приходит из
/// `NexusAndroidAppDelegate.onResume()`.
@MainActor
final class AndroidCallNotifications: NXCallPlatformNotifications {
    static let shared = AndroidCallNotifications()

    private var onForeground: (@MainActor () -> Void)?

    func reportIncoming(callID: String, peerName: String, hasVideo: Bool) -> Bool { false }
    func updateIncoming(callID: String, peerName: String, hasVideo: Bool?) {}
    func reportOutgoing(callID: String, peerName: String, hasVideo: Bool) -> Bool { false }
    func reportConnected(callID: String) {}
    func reportEnded(callID: String, reason: NXCallEndReason) {}
    func requestAnswer(callID: String) {}
    func syncMuted(callID: String, muted: Bool) {}
    func reset() {}

    // Session.maintainPush manages FCM for the entire account.
    // Avoid registering a second token when the call service attaches.
    func startPushNotifications(api: APIClient) {}
    func stopPushNotifications() {}

    func installLifecycleObserver(onForeground: @escaping @MainActor () -> Void) {
        self.onForeground = onForeground
    }

    func removeLifecycleObserver() {
        onForeground = nil
    }

    /// Вызывается из `NexusAndroidAppDelegate.onResume()` (см.
    /// Sources/NexusAndroid/NexusAndroidApp.swift).
    func notifyForeground() {
        onForeground?()
    }
}

// MARK: - Сборка платформы

/// Android-платформа общего ядра звонка. `NXCallService.shared` в SwiftPM-сборке
/// создаётся без платформы (Android подключает её в
/// `NXCallService.shared.attach(... platform:)` из NexusAndroidApp.swift).
@MainActor
enum AndroidCallPlatform {
    /// Отправка NXEK-конверта ключа звонка (callKeySender общего сервиса).
    ///
    /// `groupId` — MLS-группа звонка (для 1:1 = chatID; сам callID уже внутри
    /// конверта). APIChat резолвит и конверт отправляет `Session`: сервис не
    /// владеет MLS-состоянием и REST-перепиской. Ошибка не превращается в
    /// «продолжаем без E2EE» — сервис завершит звонок fail-closed.
    static func makeCallKeySender(session: Session) -> NXCallKeyEnvelopeSender {
        { envelope, groupId in
            try await session.sendCallKeyEnvelope(envelope, groupId: groupId)
        }
    }

    static func make() -> NXCallPlatform {
        let audio = AndroidCallAudio.shared
        return NXCallPlatform(
            mediaFactory: { callID in
                let client = AndroidLiveKitCallClient(callID: callID)
                // Имя собеседника для заголовка Android-экрана: у общего
                // протокола нет displayName, поэтому берём его из адаптера,
                // который уже проверил recipient-specific peer сервера и
                // никогда не подставляет текущего пользователя. Для
                // неизвестного собеседника остаётся нейтральное «Собеседник».
                client.displayName = AndroidCallCenter.shared.peerName
                client.onAudioRouteChanged = { [weak audio] route in
                    guard let audio else { return }
                    audio.publish(route)
                }
                client.onAudioInterruption = { [weak audio] event in
                    guard let audio else { return }
                    audio.publishInterruption(event)
                }
                client.onCallEnded = { [callID] reason, message in
                    // Родной экран звонка закрылся сам (кнопка «завершить»,
                    // back, разрыв комнаты). Терминальный переход обязан
                    // выполнить общий сервис: он отправит end/reject на сервер
                    // и снимет карточку звонка, иначе она повиснет. Если сервис
                    // уже завершил звонок сам (гонка с disconnect), повторный
                    // systemEnd не нужен — иначе он преждевременно закрыл бы
                    // терминальную карточку.
                    NXCallLog.info("android call ended by activity: \(reason) \(message ?? "")")
                    let phase = NXCallService.shared.phase
                    guard phase == .incoming || phase == .outgoing
                            || phase == .connecting || phase == .active else { return }
                    NXCallService.shared.systemEnd(callID: callID)
                }
                return client
            },
            audio: audio,
            notifications: AndroidCallNotifications.shared,
            haptics: AndroidCallHaptics())
    }
}

@MainActor
final class AndroidCallHaptics: NXCallPlatformHaptics {
    func tap() { AndroidBridge.tapFeedback() }
    func success() { AndroidBridge.feedback("success") }
    func error() { AndroidBridge.feedback("error") }
}
