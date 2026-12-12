//
//  CallKitManager.swift
//  NEXUS
//
//  Интеграция с системным экраном звонка. CallKit нужен не для красоты: без
//  него входящий VoIP-push не может разбудить приложение и показать «ответить»
//  на заблокированном экране, а звонок не попадает в системную историю.
//
//  Менеджер ничего не решает сам: CallKit-действия (ответ, сброс, mute)
//  переводятся в методы NXCallService, который остаётся единственным
//  владельцем состояния звонка. CallKit-отчёт — отражение реального звонка,
//  а не способ сделать его «успешным»: если REST-звонок не создался или умер,
//  менеджеру дают команду сообщить системе, что звонок завершён.
//
//  Все методы дергаются с главного потока; CallKit-делегат настроен на
//  main-очередь. На платформах без CallKit (Skip/Android, урезанные сборки)
//  остаётся no-op реализация с тем же API, чтобы общий код звонка собирался.
//

import Foundation

/// Причина завершения звонка в терминах CallKit, но без зависимости от
/// CallKit: общий код звонка не должен импортировать системный фреймворк.
enum NXCallKitEndReason {
    case remoteEnded
    case unanswered
    case declined
    case failed
}

#if canImport(CallKit) && canImport(UIKit) && os(iOS)
import AVFoundation
import CallKit

/// Обёртка над CXProvider/CXCallController. Не @MainActor: CXProviderDelegate
/// требует неизолированных методов, а очередь делегата — main, поэтому
/// фактический доступ к словарям идёт только с главного потока.
final class NXCallKitManager: NSObject {
    static let shared = NXCallKitManager()

    /// call_id сервера ↔ UUID CallKit. UUID нужен только системе; мост
    /// позволяет перевести действие из системного экрана в конкретный звонок.
    private var callUUIDs: [String: UUID] = [:]
    private var uuidCalls: [UUID: String] = [:]
    private var provider: CXProvider?
    private let controller = CXCallController()

    /// В юнит-тестах системный CallKit не нужен и может вести себя
    /// непредсказуемо в тестовом хосте (нет нормального UI-сеанса). Тесты
    /// звонков проверяют машину состояний, а не системный экран, поэтому
    /// отчёты в тестовом окружении не отправляются.
    private var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    private func preparedProvider() -> CXProvider {
        if let provider { return provider }
        let configuration = CXProviderConfiguration(localizedName: "NEXUS")
        configuration.supportsVideo = true
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        configuration.includesCallsInRecents = true
        let provider = CXProvider(configuration: configuration)
        provider.setDelegate(self, queue: .main)
        self.provider = provider
        return provider
    }

    private func uuid(for callID: String) -> UUID {
        if let existing = callUUIDs[callID] { return existing }
        let created = UUID()
        callUUIDs[callID] = created
        uuidCalls[created] = callID
        return created
    }

    private func forget(callID: String) {
        if let uuid = callUUIDs.removeValue(forKey: callID) {
            uuidCalls.removeValue(forKey: uuid)
        }
    }

    // MARK: - Отчёты

    /// Входящий звонок. `callID` — серверный id; `peerName` — имя для
    /// системного экрана. Если CallKit откажет (нет права/симулятор),
    /// звонок всё равно остаётся в приложении: это не ошибка звонка.
    func reportIncoming(callID: String, peerName: String, hasVideo: Bool) {
        guard !isRunningTests else { return }
        let uuid = uuid(for: callID)
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: peerName.isEmpty ? "NEXUS" : peerName)
        update.localizedCallerName = peerName.isEmpty ? "NEXUS" : peerName
        update.hasVideo = hasVideo
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        preparedProvider().reportNewIncomingCall(with: uuid, update: update) { error in
            if let error {
                // Не выдаём системный экран за факт: пишем причину и живём с
                // внутриприложенческим экраном входящего.
                NexusLog.error("callkit incoming: \(error.localizedDescription)")
            }
        }
    }

    /// Имя собеседника догрузилось после REST: обновляем системный экран.
    func updateIncoming(callID: String, peerName: String) {
        guard let uuid = callUUIDs[callID], !peerName.isEmpty else { return }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: peerName)
        update.localizedCallerName = peerName
        preparedProvider().reportCall(with: uuid, updated: update)
    }

    /// Исходящий звонок: системный экран появится сразу, ещё до ответа.
    /// Ошибка CXStartCallAction не отменяет звонок — он идёт в приложении,
    /// просто без системного экрана; поэтому не подменяем результат.
    func reportOutgoing(callID: String, peerName: String, hasVideo: Bool) {
        guard !isRunningTests else { return }
        let uuid = uuid(for: callID)
        let handle = CXHandle(type: .generic, value: peerName.isEmpty ? "NEXUS" : peerName)
        let action = CXStartCallAction(call: uuid, handle: handle)
        action.isVideo = hasVideo
        controller.request(CXTransaction(action: action)) { [weak self] error in
            if let error {
                NexusLog.error("callkit outgoing: \(error.localizedDescription)")
                return
            }
            self?.preparedProvider().reportOutgoingCall(with: uuid, startedConnectingAt: Date())
        }
    }

    /// Сервер подтвердил, что собеседник принял: отмечаем соединение.
    func reportConnected(callID: String) {
        guard let uuid = callUUIDs[callID] else { return }
        preparedProvider().reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    /// Звонок закончился. Причина влияет только на отображение в системной
    /// истории вызовов iOS.
    func reportEnded(callID: String, reason: NXCallKitEndReason) {
        guard let uuid = callUUIDs[callID] else { return }
        preparedProvider().reportCall(with: uuid, endedAt: Date(), reason: Self.systemReason(reason))
        forget(callID: callID)
    }

    private static func systemReason(_ reason: NXCallKitEndReason) -> CXCallEndedReason {
        switch reason {
        case .remoteEnded: return .remoteEnded
        case .unanswered: return .unanswered
        case .declined: return .declinedElsewhere
        case .failed: return .failed
        }
    }

    /// Приложение потеряло звонок (сброс всех сессий, выход из аккаунта).
    func reset() {
        for callID in Array(callUUIDs.keys) {
            reportEnded(callID: callID, reason: .remoteEnded)
        }
        callUUIDs = [:]
        uuidCalls = [:]
        provider?.invalidate()
        provider = nil
    }
}

extension NXCallKitManager: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        callUUIDs = [:]
        uuidCalls = [:]
        Task { @MainActor in
            NXCallService.shared.systemProviderReset()
        }
    }

    /// Начатый из приложения звонок система проводит через CXStartCallAction:
    /// без fulfill системный экран остался бы в неопределённом состоянии.
    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard let callID = uuidCalls[action.callUUID] else {
            action.fail()
            return
        }
        action.fulfill()
        Task { @MainActor in
            NXCallService.shared.systemAnswer(callID: callID)
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        if let callID = uuidCalls[action.callUUID] {
            Task { @MainActor in
                NXCallService.shared.systemEnd(callID: callID)
            }
        }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        if let callID = uuidCalls[action.callUUID] {
            Task { @MainActor in
                NXCallService.shared.systemMute(callID: callID, muted: action.isMuted)
            }
        }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        Task { @MainActor in
            NXCallService.shared.systemAudioActivated()
        }
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        Task { @MainActor in
            NXCallService.shared.systemAudioDeactivated()
        }
    }
}

#else

/// Платформа без CallKit (Skip/Android, урезанные сборки). API повторяет
/// боевой, чтобы CallService собирался без #if в каждом вызове; методы
/// действительно ничего не делают и нигде не выдают себя за системный звонок.
final class NXCallKitManager {
    static let shared = NXCallKitManager()

    func reportIncoming(callID: String, peerName: String, hasVideo: Bool) {}
    func updateIncoming(callID: String, peerName: String) {}
    func reportOutgoing(callID: String, peerName: String, hasVideo: Bool) {}
    func reportConnected(callID: String) {}
    func reportEnded(callID: String, reason: NXCallKitEndReason) {}
    func reset() {}
}

#endif
