//
//  VoIPPush.swift
//  NEXUS
//
//  PushKit-регистрация для звонков: приложение получает отдельный VoIP-токен
//  и отдаёт его серверу тем же `PUT /v1/devices/{id}/push-token`, что и
//  alert-токен, но с `voip: true` — сервер хранит их раздельно (см. task-8 /
//  docs/push). Входящий VoIP-push несёт только opaque ids (ADR-0009), имени
//  собеседника в нём нет: имя догружается запросом `GET /v1/calls/{id}`.
//
//  Честность статусов:
//    * токен не получен/сервер отверг регистрацию — состояние .failed с
//      причиной, а не «подключено»;
//    * unsigned IPA не может использовать APNs вообще: это ожидаемая ошибка,
//      и она видна в логе/состоянии;
//    * на платформах без PushKit (Skip/Android) менеджер — no-op с .unsupported.
//

import Foundation

/// Состояние VoIP-регистрации. Нужно, чтобы «пуш подключён» нигде не
/// показывалось без подтверждения сервером.
enum NXVoIPRegistrationState: Equatable {
    case unsupported
    case idle
    case registering
    case registered
    case failed(String)

    var shortText: String {
        switch self {
        case .unsupported: return "VoIP-push недоступен на этой платформе"
        case .idle: return "VoIP-токен ещё не запрошен"
        case .registering: return "Регистрируем VoIP-токен…"
        case .registered: return "VoIP-push зарегистрирован сервером"
        case .failed(let reason): return "VoIP-push не зарегистрирован: \(reason)"
        }
    }
}

#if canImport(PushKit) && canImport(UIKit) && os(iOS)
import PushKit

/// Держит PKPushRegistry и пересылает события в CallService/CallKit.
/// Очередь реестра — main, поэтому все методы и состояние живут на главном
/// потоке; из CallService менеджер вызывается как обычный объект.
final class NXVoIPPushManager: NSObject {
    static let shared = NXVoIPPushManager()

    private var registry: PKPushRegistry?
    private var api: APIClient?
    private(set) var state: NXVoIPRegistrationState = .idle

    /// Запоминает API-клиент и просит VoIP-токен. Вызывается после входа;
    /// повторный вызов безопасен.
    func start(api: APIClient) {
        self.api = api
        if registry == nil {
            let registry = PKPushRegistry(queue: .main)
            registry.delegate = self
            registry.desiredPushTypes = [.voIP]
            self.registry = registry
        }
        if state == .unsupported { state = .idle }
    }

    /// Выход из аккаунта: токен больше не нужен, реестр можно погасить.
    func stop() {
        registry?.delegate = nil
        registry?.desiredPushTypes = []
        registry = nil
        api = nil
        state = .idle
    }

    /// APNs окружение должно совпадать с подписью билда. `DEBUG` — dev-сборка;
    /// TestFlight/App Store дают sandboxReceipt даже в release-сборке.
    private var apnsEnvironment: String {
        #if DEBUG
        return "sandbox"
        #else
        if Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt" {
            return "sandbox"
        }
        return "production"
        #endif
    }

    private static func hexToken(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func register(token: String) {
        guard let api = api else {
            state = .failed("сессия не готова")
            return
        }
        state = .registering
        Task { [weak self] in
            do {
                try await api.putPushToken(provider: "apns",
                                           token: token,
                                           environment: self?.apnsEnvironment ?? "production",
                                           voip: true)
                await MainActor.run {
                    self?.state = .registered
                    NexusLog.info("callkit voip-token registered")
                }
            } catch {
                await MainActor.run {
                    self?.state = .failed(error.localizedDescription)
                    NexusLog.error("callkit voip-token: \(error.localizedDescription)")
                }
            }
        }
    }
}

extension NXVoIPPushManager: PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry,
                      didUpdate credentials: PKPushCredentials,
                      for type: PKPushType) {
        guard type == .voIP else { return }
        register(token: Self.hexToken(credentials.token))
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        guard type == .voIP else { return }
        state = .idle
    }

    func pushRegistry(_ registry: PKPushRegistry,
                      didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType,
                      completion: @escaping () -> Void) {
        guard type == .voIP else {
            completion()
            return
        }
        let dictionary = payload.dictionaryPayload
        let kind = (dictionary["kind"] as? String) ?? ""
        let callID = (dictionary["call_id"] as? String) ?? ""
        let chatID = dictionary["chat_id"] as? String

        // «Пропущенный» и мусорный пейлоад — не входящий звонок: системный
        // экран на них не показываем. CallKit-отчёт для VoIP-push обязателен
        // только когда push действительно приглашает ответить.
        guard (kind == "call" || kind.isEmpty), !callID.isEmpty else {
            completion()
            return
        }

        // ReportNewIncomingCall обязан быть вызван до completion, иначе iOS
        // завершит приложение. Поэтому состояние обновляем синхронно на main.
        let reveal: @MainActor () -> Void = {
            NXCallService.shared.handleVoIPPush(callID: callID, chatID: chatID, kind: kind)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(reveal)
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated(reveal)
            }
        }
        completion()
    }
}

#else

/// Платформа без PushKit: звонки в приложении работают, фоновых VoIP-push
/// нет. Состояние .unsupported не выдаёт себя за подключённый пуш.
final class NXVoIPPushManager {
    static let shared = NXVoIPPushManager()

    private(set) var state: NXVoIPRegistrationState = .unsupported

    func start(api: APIClient) {
        state = .unsupported
    }

    func stop() {
        state = .unsupported
    }
}

#endif
