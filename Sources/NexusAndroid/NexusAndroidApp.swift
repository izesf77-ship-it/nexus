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

/// Единственная точка, где Android-приложение подключает общий NXCallService
/// (NexusCallCore) к реальной платформе: медиа — Kotlin LiveKit Activity,
/// аудио — Kotlin AudioSwitch, уведомления — no-op (системного экрана звонка на
/// Android нет), E2EE — MLS-ключ из общего CryptoBridge.
///
/// Вызывается из Session после входа (MlsCrypto уже открыт) и при выходе из
/// аккаунта. Никакого второго call flow здесь нет: attach лишь передаёт
/// платформенные реализации и провайдер ключа.
@MainActor
enum AndroidCallAppWiring {
    /// После входа: API-клиент + MLS E2EE + Android-платформа + WS-события.
    static func sessionDidSignIn(_ session: Session) {
        let platform = AndroidCallPlatform.make()
        // Ключ звонка выводит Rust MLS-ядро (CryptoBridge, протокол
        // NXCallKeyProviding). Адаптер — прямой проброс без копирования:
        // сырые 32 байта уходят в медиа-клиент, который сам кодирует их в
        // base64url для Kotlin. Провайдера нет — звонок обязан провалиться
        // (fail closed), а не идти без E2EE.
        let keyProvider: (any NXCallE2EEKeyProviding)?
        if let bridge = session.callCryptoBridge {
            keyProvider = NXCallKeyProviderAdapter(bridge)
        } else {
            keyProvider = nil
        }
        NXCallService.shared.attach(api: session.api,
                                    me: session.me,
                                    keyProvider: keyProvider,
                                    callKeySender: AndroidCallPlatform.makeCallKeySender(session: session),
                                    platform: platform)
        AndroidCallCenter.shared.bind(to: session)
        AndroidCallCenter.shared.startRealtime(api: session.api)
    }

    /// Выход из аккаунта: активный звонок завершается на сервере, медиа
    /// гасится, WS-поток останавливается. Никаких «висящих» звонков.
    static func sessionDidSignOut() {
        AndroidCallCenter.shared.stopRealtime()
        Task { await NXCallService.shared.detach() }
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
