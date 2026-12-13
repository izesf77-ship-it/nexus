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
        RootView()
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
/// Почему не @MainActor: signOut вызывается синхронно с UI-потока, а
/// потокобезопасная регистрация задачи от актора не зависит.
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
    /// API-клиент + MLS E2EE + Android-платформу + WS-события.
    ///
    /// Возврат false — сессия успела выйти, пока шла подготовка. Тогда
    /// `phase = .signedIn` выставлять нельзя, а call flow подключать нечем:
    /// MLS-ядра у сессии уже нет.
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
        AndroidCallCenter.shared.bind(to: session)
        AndroidCallCenter.shared.startRealtime(api: session.api)
        return true
    }

    /// Выход из аккаунта: WS-поток останавливается сразу (call.*/message.* не
    /// должны дойти до вышедшей сессии), затем общий сервис отсоединяется:
    /// активный звонок получает end/reject, медиа и аудио гасятся, хуки MLS
    /// снимаются, sender/provider/transport/me очищаются внутри
    /// `NXCallService.detach()`. Задача регистрируется синхронно, поэтому вход
    /// сразу после выхода дождётся её до attach.
    nonisolated static func sessionDidSignOut() {
        let task = Task { @MainActor in
            // Сначала WS: входящий call.invite не должен прийти в аккаунт,
            // который уже вышел. После detach сервис в idle и новых событий
            // не принимает.
            AndroidCallCenter.shared.stopRealtime()
            AndroidCallCenter.shared.unbind()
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

    /* SKIP @bridge */public func onPause() {
        logger.debug("onPause")
    }

    /* SKIP @bridge */public func onStop() {
        logger.debug("onStop")
    }

    /* SKIP @bridge */public func onDestroy() {
        logger.debug("onDestroy")
    }

    /* SKIP @bridge */public func onLowMemory() {
        logger.debug("onLowMemory")
    }
}
