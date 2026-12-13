//
//  NXCallPlatform.swift
//  NEXUS / NexusCallCore
//
//  Платформенные контракты общего ядра звонка. Здесь нет ни одной реализации
//  Apple-фреймворков: состояния машины звонка хватает протоколов, а конкретные
//  классы остаются платформенными.
//
//  iOS-реализации живут в ios/Nexus/Features/Calls (LiveKit, CallKit,
//  AVAudioSession, PushKit) и связываются с ядром в
//  ios/Nexus/CallsCore/PlatformIOS/NXCallPlatformIOS.swift — файл-сборка,
//  который собирает только Xcode-приложение (в Package.swift его нет).
//  Android-реализации — Sources/NexusAndroid (AndroidLiveKitCallClient и т.д.).
//
//  Каждый протокол имеет default-реализацию «платформа ничего не умеет»: ядро
//  должно собираться и вести себя fail-closed даже там, где медиа/системного
//  экрана ещё нет, а не изображать успешный звонок.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(NexusCore)
import NexusCore
#endif

// MARK: - Медиа-клиент

/// Медиаканал одного звонка. Реализации обязаны быть безопасны при вызове с
/// главного актора. Видео в этот протокол намеренно не входит: общий слой не
/// знает про SwiftUI/Android View, а рендер остаётся платформенным (на iOS —
/// NXCallVideoViewProviding в файле-сборке приложения).
///
/// `callID` передаётся в `connect` явно: Android-мосту он нужен для привязки
/// MLS-ключа и фильтра событий чужого звонка, iOS-адаптер получает его тем же
/// параметром (и фабрика получает его при создании клиента).
@MainActor
protocol NXCallMediaClient: AnyObject {
    /// Состояние соединения для UI. Вызывается при изменении.
    var onStateChange: (@MainActor (NXCallMediaState) -> Void)? { get set }
    /// Удалённое видео появилось/пропало: UI должен перерисовать область.
    var onRemoteVideoChanged: (@MainActor () -> Void)? { get set }
    /// Локальное превью изменилось (камера включена/повёрнута).
    var onLocalVideoChanged: (@MainActor () -> Void)? { get set }
    /// Подтверждение прикладного E2EE от SDK. `.active` выставляется только
    /// после E2EEState.ok, `.failed` — когда SDK прямо сказал, что шифрование
    /// трека не работает.
    var onE2EEStateChange: (@MainActor (NXCallE2EEState) -> Void)? { get set }
    /// Шифрует ли SDK медиа на уровне приложения прямо сейчас.
    var isE2EEActive: Bool { get }

    /// Поднимает медиаканал. `e2eeKey` — только сырые 32 байта MLS-ключа
    /// (nil допустим лишь для сборок без E2EE; слой звонка обязан передать
    /// ключ и не подключаться без него). `callID` — серверный id звонка.
    func connect(url: URL, token: String, videoEnabled: Bool, callID: String,
                 e2eeKey: Data?) async throws
    func disconnect() async
    func setMicrophone(enabled: Bool) async throws
    func setCamera(enabled: Bool) async throws
    func flipCamera() async throws

    /// Ротация E2EE-ключа живого звонка (сменилась MLS-эпоха). Пересоздавать
    /// комнату не нужно: SDK получает новый материал в тот же frame cryptor.
    ///
    /// Default-реализация честно бросает ошибку: платформа, не умеющая менять
    /// ключ на живом звонке, не имеет права продолжать его на старом ключе —
    /// общий сервис по этой ошибке завершает звонок fail-closed
    /// (docs/calls/E2EE.md §5.5/§7.4 п.5). Платформа обязана переопределить
    /// метод, чтобы ротация работала: iOS — `BaseKeyProvider.setKey(keyData:)`,
    /// Android — `rtcKeyProvider.setSharedKey(0, bytes)`.
    func updateE2EEKey(_ key: Data) async throws

    /// Появился ли удалённый видеотрек. Нужно UI, чтобы отличить «видео
    /// ещё не пришло» от «видео выключено».
    var hasRemoteVideo: Bool { get }
    var hasLocalVideo: Bool { get }
}

enum NXCallMediaCapabilityError: LocalizedError, Equatable {
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let capability):
            return "Платформа не поддерживает \(capability)."
        }
    }
}

extension NXCallMediaClient {
    @MainActor
    func updateE2EEKey(_ key: Data) async throws {
        throw NXCallMediaCapabilityError.unsupported("ротацию E2EE-ключа на живом звонке")
    }
}

/// Честная заглушка медиаканала: каждый connect бросает ошибку с причиной,
/// никакой имитации «звонок идёт». Используется сборками без медиа-SDK.
@MainActor
final class NXCallUnavailableMediaClient: NXCallMediaClient {
    static let reason = "Медиаканал не подключён к этой сборке: звонок невозможен."

    var onStateChange: (@MainActor (NXCallMediaState) -> Void)?
    var onRemoteVideoChanged: (@MainActor () -> Void)?
    var onLocalVideoChanged: (@MainActor () -> Void)?
    var onE2EEStateChange: (@MainActor (NXCallE2EEState) -> Void)?

    var isE2EEActive: Bool { false }
    var hasRemoteVideo: Bool { false }
    var hasLocalVideo: Bool { false }

    func connect(url: URL, token: String, videoEnabled: Bool, callID: String,
                 e2eeKey: Data?) async throws {
        throw NXCallMediaCapabilityError.unsupported("медиаканал")
    }

    func disconnect() async {}
    func setMicrophone(enabled: Bool) async throws {
        throw NXCallMediaCapabilityError.unsupported("микрофон")
    }
    func setCamera(enabled: Bool) async throws {
        throw NXCallMediaCapabilityError.unsupported("камеру")
    }
    func flipCamera() async throws {
        throw NXCallMediaCapabilityError.unsupported("поворот камеры")
    }
}

// MARK: - Аудио

/// Аудиосессия звонка. iOS-владелец — NXCallAudioSession (AVAudioSession +
/// CallKit-окна), Android-владелец — системный слой Android-экрана звонка.
@MainActor
protocol NXCallPlatformAudio: AnyObject {
    /// Аудиосессия активна и медиа-движку разрешено играть/писать: либо окном
    /// CallKit, либо ручной активацией без системного экрана.
    var isMediaAudioReady: Bool { get }
    var onRouteChange: (@MainActor (NXCallAudioRoute) -> Void)? { get set }
    var onInterruption: (@MainActor (NXCallAudioInterruption) -> Void)? { get set }

    /// Настраивает категорию/режим до отчёта CallKit. Не активирует сессию.
    func prepareForCall(isVideo: Bool)
    /// Резервный путь без активного CallKit: активируем сессию сами.
    func activateForMedia(isVideo: Bool) throws
    /// Освобождает сессию, если её активировали сами (системную — система).
    func deactivateForMedia()
    @discardableResult func refreshRoute() -> NXCallAudioRoute
    @discardableResult func setSpeaker(enabled: Bool) throws -> NXCallAudioRoute
}

/// Заглушка для платформ, где аудио поднимает не Swift-слой: активация честно
/// бросает ошибку, поэтому звонок не может «пойти» без звука.
@MainActor
final class NXCallPlatformAudioUnavailable: NXCallPlatformAudio {
    var onRouteChange: (@MainActor (NXCallAudioRoute) -> Void)?
    var onInterruption: (@MainActor (NXCallAudioInterruption) -> Void)?
    var isMediaAudioReady: Bool { false }

    func prepareForCall(isVideo: Bool) {}
    func activateForMedia(isVideo: Bool) throws {
        throw NXCallMediaCapabilityError.unsupported("аудиосистему звонка")
    }
    func deactivateForMedia() {}
    func refreshRoute() -> NXCallAudioRoute { .unknown }
    func setSpeaker(enabled: Bool) throws -> NXCallAudioRoute { .unknown }
}

// MARK: - Уведомления / системный экран

/// Системная поверхность звонка: CallKit + PushKit на iOS, уведомления/экран
/// звонка на Android. Возврат `false` из report* означает «системного экрана
/// нет» — сервис продолжает звонок внутри приложения и не ждёт окна активации.
///
/// Жизненный цикл приложения тоже здесь: без фонового времени входящий звонок
/// из VoIP-push не доживёт до ответа, а без возврата на передний план сервис
/// не перепроверит звонок, который сервер уже закрыл.
@MainActor
protocol NXCallPlatformNotifications: AnyObject {
    func reportIncoming(callID: String, peerName: String, hasVideo: Bool) -> Bool
    func updateIncoming(callID: String, peerName: String, hasVideo: Bool?)
    func reportOutgoing(callID: String, peerName: String, hasVideo: Bool) -> Bool
    /// Только для исходящего: вызывается сервисом после медиа и E2EE.
    func reportConnected(callID: String)
    func reportEnded(callID: String, reason: NXCallEndReason)
    /// Ответ из приложения идёт через системное действие, чтобы системный
    /// экран и аудиосессия не остались в состоянии «звонит».
    func requestAnswer(callID: String)
    /// Синхронизация mute из приложения на системный экран.
    func syncMuted(callID: String, muted: Bool)
    func reset()

    /// Регистрация push-токена звонков (PushKit/FCM) после входа.
    func startPushNotifications(api: APIClient)
    func stopPushNotifications()

    /// Наблюдатель возврата приложения на передний план.
    func installLifecycleObserver(onForeground: @escaping @MainActor () -> Void)
    func removeLifecycleObserver()

    /// Фоновое время для входящего звонка, разбуженного push. Идемпотентно.
    func beginRingingBackgroundTask()
    func endRingingBackgroundTask()
}

extension NXCallPlatformNotifications {
    // Платформа без push/lifecycle просто ничего не делает: поведение звонка
    // в приложении от этого не меняется.
    @MainActor func startPushNotifications(api: APIClient) {}
    @MainActor func stopPushNotifications() {}
    @MainActor func installLifecycleObserver(onForeground: @escaping @MainActor () -> Void) {}
    @MainActor func removeLifecycleObserver() {}
    @MainActor func beginRingingBackgroundTask() {}
    @MainActor func endRingingBackgroundTask() {}
}

/// Заглушка: системного экрана нет, все отчёты — «недоступно». Сервис тогда
/// ведёт звонок внутри приложения (ручная активация аудио) и не выдумывает
/// connected.
@MainActor
final class NXCallPlatformNotificationsUnavailable: NXCallPlatformNotifications {
    func reportIncoming(callID: String, peerName: String, hasVideo: Bool) -> Bool { false }
    func updateIncoming(callID: String, peerName: String, hasVideo: Bool?) {}
    func reportOutgoing(callID: String, peerName: String, hasVideo: Bool) -> Bool { false }
    func reportConnected(callID: String) {}
    func reportEnded(callID: String, reason: NXCallEndReason) {}
    func requestAnswer(callID: String) {}
    func syncMuted(callID: String, muted: Bool) {}
    func reset() {}
}

// MARK: - Тактильная обратная связь

/// Тактильный отклик звонка. Вынесен отдельно от CallKit: на Android это
/// вибрация, на iOS — UIFeedbackGenerator; общий слой не должен знать ни то,
/// ни другое.
@MainActor
protocol NXCallPlatformHaptics: AnyObject {
    func tap()
    func success()
    func error()
}

@MainActor
final class NXCallPlatformHapticsNoop: NXCallPlatformHaptics {
    func tap() {}
    func success() {}
    func error() {}
}

// MARK: - Наблюдение за состоянием

/// Наблюдатель состояния звонка для платформ без Combine/SwiftUI. iOS-приложение
/// использует его же для SwiftUI-моста (ObservableObject-обёртка в файле-сборке),
/// Android-UI (Fuse) — для перерисовки Compose.
///
/// Сервис вызывает слушателей на главном акторе после каждого изменения
/// наблюдаемого состояния (фаза/сессия/ошибка/работа/таймер/видео/история).
@MainActor
protocol NXCallStateObserving: AnyObject {
    func callServiceDidChangeState(_ service: NXCallService)
}

// MARK: - Сборка платформы

/// Полный набор платформенных зависимостей общего ядра. iOS собирает его в
/// ios/Nexus/CallsCore/PlatformIOS/NXCallPlatformIOS.swift, Android — в
/// Sources/NexusAndroid (mode: native, @Observable-обёртка поверх слушателя).
@MainActor
struct NXCallPlatform {
    let mediaFactory: @MainActor (String) -> any NXCallMediaClient
    let audio: any NXCallPlatformAudio
    let notifications: any NXCallPlatformNotifications
    let haptics: any NXCallPlatformHaptics

    init(mediaFactory: @escaping @MainActor (String) -> any NXCallMediaClient,
         audio: any NXCallPlatformAudio,
         notifications: any NXCallPlatformNotifications,
         haptics: (any NXCallPlatformHaptics)? = nil) {
        self.mediaFactory = mediaFactory
        self.audio = audio
        self.notifications = notifications
        self.haptics = haptics ?? NXCallPlatformHapticsNoop()
    }

    /// Сборка без медиа/аудио/системного экрана: ядро работает, любой звонок
    /// честно проваливается на шаге медиа. Это состояние по умолчанию для
    /// Swift-пакета и юнит-тестов.
    @MainActor static var unavailable: NXCallPlatform {
        NXCallPlatform(mediaFactory: { _ in NXCallUnavailableMediaClient() },
                       audio: NXCallPlatformAudioUnavailable(),
                       notifications: NXCallPlatformNotificationsUnavailable())
    }
}

// MARK: - Слушатели

/// Слабая ссылка на слушателя: сервис — синглтон, слушатели — экраны, и
/// удерживать их сервисом нельзя.
final class NXCallWeakObserver {
    weak var value: (any NXCallStateObserving)?

    init(_ value: any NXCallStateObserving) {
        self.value = value
    }
}
