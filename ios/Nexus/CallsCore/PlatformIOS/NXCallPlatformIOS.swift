//
//  NXCallPlatformIOS.swift
//  NEXUS
//
//  iOS-сборка платформенных зависимостей общего ядра звонка
//  (ios/Nexus/CallsCore/NXCallPlatform.swift).
//
//  ЭТОТ ФАЙЛ НЕ ВХОДИТ В Package.swift (NexusCallCore перечисляет файлы
//  поимённо) и собирается только Xcode-приложением: XcodeGen берёт всю папку
//  ios/Nexus/**, поэтому здесь можно ссылаться на app-only типы
//  (NXLiveKitCallClient, NXCallKitManager, NXCallAudioSession, NXVoIPPushManager,
//  Haptics, SwiftUI). На Android этот файл не компилируется — там платформу
//  собирает Sources/NexusAndroid.
//
//  Здесь только связывание, без второго состояния звонка: реализациями
//  остаются существующие классы из ios/Nexus/Features/Calls. Адаптеры
//  добавляются расширениями, чтобы не переписывать платформенные файлы:
//    * NXCallMediaClient   ← NXLiveKitNativeClient / NXUnavailableLiveKitClient
//      (+ явный callID в connect; старый connect остаётся для тестов);
//    * NXCallPlatformAudio ← NXCallAudioSession (уже совпадает по API);
//    * NXCallPlatformNotifications ← NXCallKitManager (+ PushKit, фон, foreground);
//    * NXCallPlatformHaptics ← Haptics.
//
//  NEXUS_IOS_APP — условие сборки Xcode-таргета (ios/project.yml). По нему
//  общий NXCallService.shared собирает именно эту платформу. В Swift-пакете
//  (Skip/Android и iOS-проход метаданных) флаг не задан, поэтому пакет не
//  видит ни этого файла, ни iOS-реализаций.
//

import Foundation
import SwiftUI
#if canImport(UIKit) && os(iOS)
import UIKit
#endif

// MARK: - Видео: SwiftUI-мост

/// Платформенное рендеринг-расширение медиаканала. В общий протокол
/// NXCallMediaClient видео не входит (Android рисует его в Activity, а не в
/// SwiftUI); CallScreens получает эти два метода через расширение NXCallService
/// ниже.
@MainActor
protocol NXCallVideoViewProviding: AnyObject {
    func remoteVideoView() -> AnyView?
    func localVideoView() -> AnyView?
}

extension NXUnavailableLiveKitClient: NXCallVideoViewProviding {}

#if canImport(LiveKit)
extension NXLiveKitNativeClient: NXCallVideoViewProviding {}
#endif

// MARK: - Медиа: адаптация к общему протоколу

// Старый NXLiveKitCallClient.connect не знал callID: на iOS клиенту он для
// привязки MLS-ключа не нужен (ключ приходит Data в connect), но общий контракт
// обязан передавать его явно — Android-мосту он нужен. Новый метод просто
// пробрасывает старый, сохраняя iOS-поведение без дублирования логики.
extension NXUnavailableLiveKitClient: NXCallMediaClient {
    func connect(url: URL, token: String, videoEnabled: Bool, callID: String,
                 e2eeKey: Data?) async throws {
        try await connect(url: url, token: token, videoEnabled: videoEnabled, e2eeKey: e2eeKey)
    }
}

#if canImport(LiveKit)
extension NXLiveKitNativeClient: NXCallMediaClient {
    func connect(url: URL, token: String, videoEnabled: Bool, callID: String,
                 e2eeKey: Data?) async throws {
        try await connect(url: url, token: token, videoEnabled: videoEnabled, e2eeKey: e2eeKey)
    }
}
#endif

/// Фабрика медиаканала для iOS: выбирает настоящий LiveKit или честную
/// заглушку так же, как NXLiveKitClientFactory.make(), но возвращает общий
/// протокол и получает callID.
@MainActor
private enum NXCallIOSMedia {
    static func make(callID: String) -> any NXCallMediaClient {
        #if canImport(LiveKit)
        if NXLiveKitClientFactory.isLinked {
            return NXLiveKitNativeClient()
        }
        #endif
        return NXUnavailableLiveKitClient()
    }
}

// MARK: - Аудио

// Требования NXCallPlatformAudio — подмножество уже реализованного
// NXCallAudioSessionDriving, поэтому конформанс пустой.
extension NXCallAudioSession: NXCallPlatformAudio {}

// MARK: - Системный экран, push, фон

/// Хранилище iOS-объектов, которые нельзя положить в extension:
/// наблюдатель возврата на передний план и фоновое время звонка.
#if canImport(UIKit) && os(iOS)
@MainActor
private enum NXCallIOSLifecycle {
    static var foregroundObserver: NSObjectProtocol?
    static var ringingBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    static func endRingingBackgroundTask() {
        guard ringingBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(ringingBackgroundTask)
        ringingBackgroundTask = .invalid
    }
}
#endif

extension NXCallKitManager: NXCallPlatformNotifications {
    // Общий слой знает только NXCallEndReason; системный CXCallEndedReason
    // выбирает уже существующий NXCallKitEndReason.
    func reportEnded(callID: String, reason: NXCallEndReason) {
        reportEnded(callID: callID, reason: Self.callKitReason(for: reason))
    }

    private static func callKitReason(for reason: NXCallEndReason) -> NXCallKitEndReason {
        switch reason {
        case .remoteEnded: return .remoteEnded
        case .unanswered: return .unanswered
        case .declined: return .declined
        case .failed: return .failed
        }
    }

    func startPushNotifications(api: APIClient) {
        NXVoIPPushManager.shared.start(api: api)
    }

    func stopPushNotifications() {
        NXVoIPPushManager.shared.stop()
    }

    func installLifecycleObserver(onForeground: @escaping @MainActor () -> Void) {
        #if canImport(UIKit) && os(iOS)
        guard NXCallIOSLifecycle.foregroundObserver == nil else { return }
        NXCallIOSLifecycle.foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main) { _ in
                Task { @MainActor in onForeground() }
            }
        #endif
    }

    func removeLifecycleObserver() {
        #if canImport(UIKit) && os(iOS)
        if let observer = NXCallIOSLifecycle.foregroundObserver {
            NotificationCenter.default.removeObserver(observer)
            NXCallIOSLifecycle.foregroundObserver = nil
        }
        #endif
    }

    func beginRingingBackgroundTask() {
        #if canImport(UIKit) && os(iOS)
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              NXCallIOSLifecycle.ringingBackgroundTask == .invalid,
              UIApplication.shared.applicationState != .active else { return }
        NXCallIOSLifecycle.ringingBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "nexus.call.ring") {
                Task { @MainActor in
                    NXCallIOSLifecycle.endRingingBackgroundTask()
                }
            }
        #endif
    }

    func endRingingBackgroundTask() {
        #if canImport(UIKit) && os(iOS)
        NXCallIOSLifecycle.endRingingBackgroundTask()
        #endif
    }
}

// MARK: - Тактильная обратная связь

@MainActor
final class NXCallHapticsIOS: NXCallPlatformHaptics {
    static let shared = NXCallHapticsIOS()

    func tap() { Haptics.tap() }
    func success() { Haptics.success() }
    func error() { Haptics.error() }
}

// MARK: - Сборка платформы

/// iOS-платформа общего ядра звонка. NXCallService.shared ссылается на неё из
/// общего файла под `#if NEXUS_IOS_APP`.
@MainActor
enum NXCallPlatformIOS {
    static let shared = NXCallPlatform(
        mediaFactory: { callID in NXCallIOSMedia.make(callID: callID) },
        audio: NXCallAudioSession.shared,
        notifications: NXCallKitManager.shared,
        haptics: NXCallHapticsIOS.shared)
}

// MARK: - Видео для CallScreens

/// CallScreens вызывает calls.remoteVideoView()/localVideoView() как раньше;
/// общий слой про SwiftUI не знает, поэтому мост живёт здесь, в iOS-сборке.
@MainActor
extension NXCallService {
    func remoteVideoView() -> AnyView? {
        // videoRevision читается намеренно: SwiftUI должен пересчитать слой,
        // когда трек появился/пропал.
        _ = videoRevision
        return (currentMediaClient as? NXCallVideoViewProviding)?.remoteVideoView()
    }

    func localVideoView() -> AnyView? {
        _ = videoRevision
        return (currentMediaClient as? NXCallVideoViewProviding)?.localVideoView()
    }
}
