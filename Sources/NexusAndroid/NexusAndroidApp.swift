import Foundation
import SkipFuse
import SwiftUI
import NexusCore
import NexusCallCore

/// A logger for the NexusAndroid module.
let logger: Logger = Logger(subsystem: "com.nexus.messenger.android", category: "NexusAndroid")

/// The shared top-level view for the app, loaded from the platform-specific App delegates below.
///
/// The default implementation merely loads the `ContentView` for the app and logs a message.
/* SKIP @bridge */public struct NexusAndroidRootView : View {
    /* SKIP @bridge */public init() {
    }

    public var body: some View {
        NXDesignFixture()
    }
}

// MARK: - Подключение общего слоя звонка

/// Очередь teardown-задач call flow.
///
/// `Session.signOut()` синхронный (вызывается из кнопки UI) и обязан
/// зарегистрировать detach ДО того, как станет возможен следующий вход. Сам
/// `NXCallService.detach()` асинхронный, поэтому задача складывается сюда под
/// замком — без hop-а на главный актор, иначе мгновенный «выход → вход» успел
/// бы подключить новую сессию раньше регистрации старого teardown-а, а тот
/// затем погасил бы уже новый transport. `sessionDidSignIn` ждёт её через
/// `drain()` перед attach.
///
/// Почему не @MainActor: `drain()` ждёт очередь из `establish` (nonisolated
/// async) и из `sessionDidSignIn`; потокобезопасная регистрация от актора не
/// зависит, а `sessionDidSignOut` на главном акторе кладёт задачу сюда
/// синхронно, до возврата из `Session.signOut()`.
final class AndroidCallTeardown: @unchecked Sendable {
    static let shared = AndroidCallTeardown()

    private let lock = NSLock()
    private var pending: Task<Void, Never>?

    private init() {}

    func register(_ task: Task<Void, Never>) {
        lock.lock()
        defer { lock.unlock() }
        pending = task
    }

    /// Ждёт все зарегистрированные teardown-ы. Задача, зарегистрированная во
    /// время ожидания (повторный выход), тоже будет дождана.
    func drain() async {
        while let task = takePending() {
            await task.value
        }
    }

    private func takePending() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        let task = pending
        pending = nil
        return task
    }
}

/// Единственная точка, где Android-приложение подключает общий NXCallService
/// (NexusCallCore) к реальной платформе: медиа — Kotlin LiveKit Activity,
/// аудио — Kotlin AudioSwitch, уведомления — no-op (системного экрана звонка на
/// Android нет), E2EE — MLS-ключ из общего CryptoBridge.
///
/// Вызывается из Session после входа (MLS-ядро уже открыто) и при выходе из
/// аккаунта. Никакого второго call flow здесь нет: attach лишь передаёт
/// платформенные реализации, провайдер ключа и отправитель NXEK.
@MainActor
enum AndroidCallAppWiring {
    /// После входа: дожидаемся teardown прошлой сессии, затем подключаем
    /// API-клиент + MLS E2EE + Android-платформу к общему `NXCallService` и
    /// привязываем `AndroidCallCenter` к сессии.
    ///
    /// Возврат false — сессия успела выйти, пока шла подготовка. Тогда
    /// `phase = .signedIn` выставлять нельзя, а call flow подключать нечем:
    /// MLS-ядра у сессии уже нет.
    ///
    /// WS здесь НЕ стартует: сессия ещё не `.signedIn`. Старт realtime — только
    /// из `sessionDidBecomeReady` после `phase = .signedIn`.
    @discardableResult
    static func sessionDidSignIn(_ session: Session) async -> Bool {
        // detach прошлой сессии обязан завершиться до attach: иначе поздняя
        // уборка погасила бы transport нового входа (race logout → login).
        await AndroidCallTeardown.shared.drain()
        // Пока ждали detach, мог случиться выход: у сессии больше нет
        // MLS-ядра, значит звонить нечем — не подключаем call flow.
        guard let bridge = session.callCryptoBridge else { return false }
        let platform = AndroidCallPlatform.make()
        // Ключ звонка выводит Rust MLS-ядро (CryptoBridge, протокол
        // NXCallKeyProviding). Адаптер — прямой проброс без копирования:
        // сырые 32 байта уходят в медиа-клиент, который сам кодирует их в
        // base64url для Kotlin. attach декларативен: provider/sender — ровно
        // значения текущего входа (включая nil), поэтому ключи прошлой сессии
        // в сервисе не переживают выход.
        NXCallService.shared.attach(api: session.api,
                                    me: session.me,
                                    keyProvider: NXCallKeyProviderAdapter(bridge),
                                    callKeySender: AndroidCallPlatform.makeCallKeySender(session: session),
                                    platform: platform)
        // Сервис мог отказать в attach (не та сессия/состояние): тогда
        // signed-in UI не должен получить право звонить.
        guard NXCallService.shared.isAttached else { return false }
        // Старый транспорт (если почему-то жив) и его колбэки гасим ДО
        // привязки: поколение realtime-транспорта инвалидирует старые замыкания.
        AndroidCallCenter.shared.stopRealtime()
        AndroidCallCenter.shared.bind(to: session)
        // Realtime НЕ стартуем: сессия ещё не `.signedIn`. Порядок:
        // attach -> bind -> phase = .signedIn -> sessionDidBecomeReady -> WS.
        return true
    }

    /// После того как `Session.establish` выставил `phase = .signedIn`:
    /// единственная точка старта realtime. Возвращает false, если сессия уже
    /// не та/не готова (например, выход успел между signedIn и этим вызовом).
    ///
    /// WS нельзя поднимать до готовности: событие, пришедшее в окно «transport
    /// уже есть, а сессия ещё не signedIn / не attached», раньше подтверждалось
    /// (`.drop`) и терялось. Теперь порядок такой:
    /// attach -> bind -> phase = .signedIn -> sessionDidBecomeReady -> WS.
    /// Повторный вызов безопасен: `startRealtime` идемпотентен и создаёт не
    /// больше одного RealtimeClient на вход.
    @MainActor
    @discardableResult
    static func sessionDidBecomeReady(_ session: Session) -> Bool {
        guard session.phase == .signedIn else {
            NexusDiagnostics.record(.wsDisconnected, result: "skipped", fields: [
                .reason: "session_not_signed_in",
                .wsState: "disconnected",
            ])
            return false
        }
        guard NXCallService.shared.isAttached else {
            NexusDiagnostics.record(.wsDisconnected, result: "skipped", fields: [
                .reason: "call_service_not_attached",
                .wsState: "disconnected",
            ])
            return false
        }
        guard AndroidCallCenter.shared.isBound(to: session) else {
            NexusDiagnostics.record(.wsDisconnected, result: "skipped", fields: [
                .reason: "session_not_bound",
                .wsState: "disconnected",
            ])
            return false
        }
        return AndroidCallCenter.shared.startRealtime(api: session.api)
    }

    /// Выход из аккаунта: WS-поток и привязка UI останавливаются синхронно,
    /// до возврата из `Session.signOut()` (call.*/message.* не должны прийти в
    /// вышедшую сессию), затем общий сервис отсоединяется асинхронно:
    /// активный звонок получает end/reject, медиа и аудио гасятся, хуки MLS
    /// снимаются, sender/provider/transport/me очищаются внутри
    /// `NXCallService.detach()`. Задача регистрируется синхронно, поэтому вход
    /// сразу после выхода дождётся её до attach; старый stop уже выполнен до
    /// начала нового входа и не может погасить новый transport.
    @MainActor
    static func sessionDidSignOut() {
        // 1. Синхронная часть: stopRealtime инвалидирует поколение колбэков и
        //    гасит транспорт, unbind снимает привязку и слушателя. Никаких
        //    await до этой точки — иначе событие успело бы прийти в вышедший
        //    аккаунт, а отложенный stop мог бы задеть уже новый вход.
        AndroidCallCenter.shared.stopRealtime()
        AndroidCallCenter.shared.unbind()
        // 2. Асинхронная часть: только detach. Задача регистрируется
        //    синхронно в AndroidCallTeardown — до того, как станет возможен
        //    следующий вход.
        let task = Task { @MainActor in
            await NXCallService.shared.detach()
        }
        AndroidCallTeardown.shared.register(task)
    }
}

/// Global application delegate functions.
///
/// These functions can update a shared observable object to communicate app state changes to interested views.
/* SKIP @bridge */public final class NexusAndroidAppDelegate : Sendable {
    /* SKIP @bridge */public static let shared = NexusAndroidAppDelegate()

    private init() {
    }

    /* SKIP @bridge */public func onInit() {
        logger.debug("onInit")
    }

    /* SKIP @bridge */public func onLaunch() {
        logger.debug("onLaunch")
    }

    /// Возврат приложения на передний план: shared call flow перепроверяет
    /// звонок по REST — пока процесс спал, WS-события могли потеряться.
    /* SKIP @bridge */public func onResume() {
        logger.debug("onResume")
        Task { @MainActor in
            AndroidCallNotifications.shared.notifyForeground()
        }
    }

    /* SKIP @bridge */public func onPushTap(_ route: String) {
        Task { @MainActor in NXPushTap.receive(route) }
    }

    /* SKIP @bridge */public func onChatBack() {
        Task { @MainActor in NXChatBack.action?() }
    }

    /* SKIP @bridge */public func onPause() {
        logger.debug("onPause")
    }

    /* SKIP @bridge */public func onStop() {
        logger.debug("onStop")
        Task { @MainActor in NXScreenLock.shared.background() }
    }

    /* SKIP @bridge */public func onDestroy() {
        logger.debug("onDestroy")
    }

    /* SKIP @bridge */public func onLowMemory() {
        logger.debug("onLowMemory")
    }
}
