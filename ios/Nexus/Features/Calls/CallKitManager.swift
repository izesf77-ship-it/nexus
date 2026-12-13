//
//  CallKitManager.swift
//  NEXUS
//
//  Интеграция с системным экраном звонка. CallKit нужен не для красоты: без
//  него входящий VoIP-push не может разбудить приложение и показать «ответить»
//  на заблокированном экране, а звонок не попадает в системную историю.
//
//  Менеджер ничего не решает сам: CallKit-действия (ответ, сброс, mute)
//  переводятся в методы NXCallService — единственного владельца состояния
//  звонка (общий слой: ios/Nexus/CallsCore/NXCallService.swift). Платформенный
//  контракт системного экрана — NXCallPlatformNotifications
//  (ios/Nexus/CallsCore/NXCallPlatform.swift). Отчёт в CallKit — отражение
//  реального звонка, а не способ сделать его «успешным»:
//    * reportOutgoingCall(connectedAt:) отправляется только после медиа И
//      подтверждённого E2EE (это делает сервис, менеджер лишь не дублирует);
//    * reportCall(endedAt:reason:) обязателен на любом конце, иначе на
//      локскрине останется висеть звонок;
//    * дубли действий из системного экрана отсекаются NXCallKitActionState:
//      второй answer/end не должен ни порождать второй REST-запрос, ни
//      ломать аудиосессию.
//
//  Аудиосессией владеет NXCallAudioSession (CallAudioSession.swift): здесь
//  только пробрасываются окна provider(_:didActivate:) / provider(_:didDeactivate:),
//  в которых LiveKit-движку разрешено включаться и в которых он обязан замолчать.
//
//  Личность на системном экране — viewer-relative и безопасная:
//    * входящий: localizedCallerName = инициатор; исходящий: вызываемый;
//    * имя проходит через NXCallIdentityGate: профиль самого аккаунта в
//      качестве звонящего не показывается никогда, пока личность не
//      подтверждена — нейтральная метка «NEXUS»;
//    * remoteHandle выбирается один раз при отчёте (username/имя), а
//      updateIncoming меняет только localizedCallerName: handle, по которому
//      CallKit/история вызовов сопоставляют человека, не «переезжает» при
//      догрузке профиля;
//    * CallKit API не принимает фото звонящего (в CXCallUpdate такого поля
//      нет), поэтому аватар обновляется только в in-app (SwiftUI) слое.
//
//  Все методы менеджера дергаются с главного потока; CXProvider настроен на
//  main-очередь. Конформанс к общему протоколу связывает app-only сборка
//  CallsCore/PlatformIOS/NXCallPlatformIOS.swift; для iOS-сборки без CallKit
//  остаётся no-op реализация с тем же API, чтобы общий код собирался.
//

import Foundation

/// Причина завершения звонка в терминах CallKit, но без зависимости от самого
/// CallKit. Общий слой звонка знает только платформенно-нейтральный
/// `NXCallEndReason` (ios/Nexus/CallsCore/NXCallDomain.swift); этот enum —
/// iOS-внутренний мост: app-only сборка платформы
/// (CallsCore/PlatformIOS/NXCallPlatformIOS.swift) переводит `NXCallEndReason`
/// в него, а `NXCallKitManager` — в `CXCallEndedReason`. Пока мост живёт в
/// shim, enum и 3-аргументный reportEnded ниже обязаны оставаться здесь.
enum NXCallKitEndReason: Equatable {
    case remoteEnded
    case unanswered
    case declined
    case failed
}

/// Идемпотентность действий CallKit, вынесенная из системного фреймворка:
/// проверяется юнит-тестами без живого CallKit. Один раз ответили — второй
/// answer является повтором, а не вторым звонком.
struct NXCallKitActionState {
    private var answered: Set<UUID> = []
    private var ended: Set<UUID> = []
    private var muteInFlight: Set<UUID> = []

    /// true — действие нужно выполнить; false — это повтор.
    mutating func beginAnswer(_ call: UUID) -> Bool {
        guard !answered.contains(call) else { return false }
        answered.insert(call)
        return true
    }

    /// true — действие нужно выполнить; false — это повтор.
    mutating func beginEnd(_ call: UUID) -> Bool {
        guard !ended.contains(call) else { return false }
        ended.insert(call)
        return true
    }

    /// true — mute можно применять; false — предыдущий mute ещё в полёте.
    mutating func beginMute(_ call: UUID) -> Bool {
        guard !muteInFlight.contains(call) else { return false }
        muteInFlight.insert(call)
        return true
    }

    mutating func finishMute(_ call: UUID) {
        muteInFlight.remove(call)
    }

    mutating func forget(_ call: UUID) {
        answered.remove(call)
        ended.remove(call)
        muteInFlight.remove(call)
    }

    mutating func reset() {
        answered.removeAll()
        ended.removeAll()
        muteInFlight.removeAll()
    }
}

#if canImport(CallKit) && canImport(UIKit) && os(iOS)

import AVFoundation
import CallKit

/// То, что сервис звонка ждёт от системного экрана, теперь объявлено в общем
/// ядре как `NXCallPlatformNotifications`
/// (ios/Nexus/CallsCore/NXCallPlatform.swift): тот же протокол использует
/// Android. Конформанс `NXCallKitManager` к нему добавляет app-only сборка
/// платформы (PlatformIOS/NXCallPlatformIOS.swift), поэтому здесь конформанс
/// НЕ объявляется (иначе он был бы объявлен дважды). PushKit, фоновое время и
/// foreground-наблюдатель живут в той же сборке платформы.
///
/// `reportEnded(callID:reason:)` ниже принимает iOS-внутренний
/// `NXCallKitEndReason` и вызывается из моста shim; общий слой передаёт
/// платформенно-нейтральный `NXCallEndReason`.
@MainActor
final class NXCallKitManager: NSObject {
    static let shared = NXCallKitManager()

    /// call_id сервера ↔ UUID CallKit. UUID нужен только системе; мост
    /// позволяет перевести действие из системного экрана в конкретный звонок.
    private var callUUIDs: [String: UUID] = [:]
    private var uuidCalls: [UUID: String] = [:]
    /// Какие звонки отчитаны как исходящие: reportOutgoingCall(connectedAt:)
    /// допустим только для них, а не для принятого входящего.
    private var outgoingCallIDs: Set<String> = []
    private var connectedCallIDs: Set<String> = []
    /// Ожидаемое эхо собственного CXSetMutedCallAction: сервис уже применил
    /// mute к медиа, поэтому эхо нужно просто fulfill, а не применять снова.
    private var pendingMuteEcho: [UUID: Bool] = [:]
    private var actionState = NXCallKitActionState()
    private var provider: CXProvider?
    private let controller = CXCallController()

    /// В юнит-тестах системный CallKit не нужен и может вести себя
    /// непредсказуемо в тестовом хосте (нет нормального UI-сеанса). Тесты
    /// звонков проверяют машину состояний и наш слой, а не системный экран,
    /// поэтому отчёты в тестовом окружении не отправляются.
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

    private func forget(callID: String, uuid: UUID? = nil) {
        let resolved = uuid ?? callUUIDs[callID]
        callUUIDs.removeValue(forKey: callID)
        outgoingCallIDs.remove(callID)
        connectedCallIDs.remove(callID)
        if let resolved {
            uuidCalls.removeValue(forKey: resolved)
            pendingMuteEcho.removeValue(forKey: resolved)
            actionState.forget(resolved)
        }
    }

    private func forgetAll() {
        callUUIDs.removeAll()
        uuidCalls.removeAll()
        outgoingCallIDs.removeAll()
        connectedCallIDs.removeAll()
        pendingMuteEcho.removeAll()
        actionState.reset()
    }

    // MARK: - Отчёты

    /// Входящий звонок. `callID` — серверный id; `peerName` — имя для
    /// системного экрана. Если CallKit откажет (нет права/симулятор), вернём
    /// false: звонок остаётся в приложении, это не ошибка звонка.
    func reportIncoming(callID: String, peerName: String, hasVideo: Bool) -> Bool {
        guard !isRunningTests else { return false }
        if callUUIDs[callID] != nil { return true }
        // На заблокированном экране iOS требует playAndRecord ещё до отчёта
        // о входящем звонке, иначе системный экран может не появиться.
        NXCallAudioSession.shared.prepareForCall(isVideo: hasVideo)
        let uuid = uuid(for: callID)
        // Имя звонящего — только инициатор и только подтверждённое. Если
        // session.peer окажется профилем самого аккаунта (или peer ещё не
        // известен), gate вернёт нейтральную метку.
        let label = NXCallIdentityGate.shared.callKitIncomingLabel(proposed: peerName,
                                                                   callID: callID)
        let handleValue = NXCallIdentityGate.shared.callKitIncomingHandle(proposed: peerName,
                                                                          callID: callID)
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic,
                                       value: handleValue.isEmpty ? "NEXUS" : handleValue)
        update.localizedCallerName = label.isEmpty ? "NEXUS" : label
        update.hasVideo = hasVideo
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        preparedProvider().reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            guard let error else { return }
            // Не выдаём системный экран за факт: сообщаем сервису, что окна
            // CallKit не будет, и он поднимет медиа с ручной активацией.
            NexusLog.error("callkit incoming: \(error.localizedDescription)")
            Task { @MainActor in
                self?.dropReport(callID: callID, uuid: uuid)
                NXCallService.shared.systemCallKitReportUnavailable(callID: callID)
            }
        }
        return true
    }

    /// Имя собеседника/вид звонка догрузились после REST: обновляем системный
    /// экран, не пересоздавая звонок.
    func updateIncoming(callID: String, peerName: String, hasVideo: Bool?) {
        guard let uuid = callUUIDs[callID] else { return }
        let update = CXCallUpdate()
        var changed = false
        // remoteHandle намеренно не трогаем: он стабилен и выбран при отчёте.
        // Меняется только localizedCallerName, и только на проверенный
        // профиль. CallKit не умеет фото — аватар живёт в SwiftUI.
        if let label = NXCallIdentityGate.shared.callKitUpdatedLabel(proposed: peerName,
                                                                     callID: callID) {
            update.localizedCallerName = label
            changed = true
        }
        if let hasVideo {
            update.hasVideo = hasVideo
            changed = true
        }
        guard changed else { return }
        preparedProvider().reportCall(with: uuid, updated: update)
    }

    /// Исходящий звонок: системный экран появится сразу, ещё до ответа.
    /// reportOutgoingCall(startedConnectingAt:) отправляется после fulfill
    /// CXStartCallAction — как требует CallKit.
    func reportOutgoing(callID: String, peerName: String, hasVideo: Bool) -> Bool {
        guard !isRunningTests else { return false }
        if callUUIDs[callID] != nil { return true }
        NXCallAudioSession.shared.prepareForCall(isVideo: hasVideo)
        let uuid = uuid(for: callID)
        outgoingCallIDs.insert(callID)
        // На другом конце — вызываемый; собственное имя сюда попасть не должно.
        let handleValue = NXCallIdentityGate.shared.callKitOutgoingHandle(proposed: peerName,
                                                                          callID: callID)
        let handle = CXHandle(type: .generic,
                              value: handleValue.isEmpty ? "NEXUS" : handleValue)
        let action = CXStartCallAction(call: uuid, handle: handle)
        action.isVideo = hasVideo
        controller.request(CXTransaction(action: action)) { [weak self] error in
            guard let error else { return }
            NexusLog.error("callkit outgoing: \(error.localizedDescription)")
            Task { @MainActor in
                self?.dropReport(callID: callID, uuid: uuid)
                NXCallService.shared.systemCallKitReportUnavailable(callID: callID)
            }
        }
        return true
    }

    /// Сервер и медиа подтвердили звонок (E2EE включён). Только исходящему
    /// CallKit умеет сообщать connectedAt; входящий считается принятым после
    /// fulfill CXAnswerCallAction. Дубли отсекаются.
    func reportConnected(callID: String) {
        guard !isRunningTests else { return }
        guard outgoingCallIDs.contains(callID),
              connectedCallIDs.insert(callID).inserted,
              let uuid = callUUIDs[callID] else { return }
        NexusLog.info("callkit: outgoing call connected after media and E2EE")
        preparedProvider().reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    /// Звонок закончился. Причина влияет только на отображение в системной
    /// истории вызовов iOS. Повторный отчёт для того же call_id — no-op:
    /// после первого отчёта маппинг удалён.
    ///
    /// Это iOS-внутренняя половина моста: общий слой вызывает
    /// `NXCallPlatformNotifications.reportEnded(callID:reason:)` с
    /// `NXCallEndReason`, app-only сборка платформы переводит её в
    /// `NXCallKitEndReason` и приходит сюда. Тип причины и этот overload
    /// обязаны оставаться, пока мост живёт в shim.
    func reportEnded(callID: String, reason: NXCallKitEndReason) {
        guard let uuid = callUUIDs[callID] else { return }
        preparedProvider().reportCall(with: uuid, endedAt: Date(), reason: Self.systemReason(reason))
        forget(callID: callID, uuid: uuid)
    }

    /// Ответ из приложения. Без CXAnswerCallAction системный экран остался бы
    /// «звонящим», а CallKit не активировал бы аудиосессию, которая нужна
    /// LiveKit. Если отчёта нет (CallKit недоступен) — сразу говорим сервису
    /// отвечать напрямую.
    func requestAnswer(callID: String) {
        guard !isRunningTests, let uuid = callUUIDs[callID] else {
            NXCallService.shared.systemAnswerRequestFailed(callID: callID)
            return
        }
        let action = CXAnswerCallAction(call: uuid)
        controller.request(CXTransaction(action: action)) { [weak self] error in
            guard let error else { return }
            NexusLog.error("callkit answer: \(error.localizedDescription)")
            Task { @MainActor in
                self?.dropReport(callID: callID, uuid: uuid)
                NXCallService.shared.systemAnswerRequestFailed(callID: callID)
            }
        }
    }

    /// Mute включили в приложении: системный экран должен показать то же.
    /// Эхо собственного действия не проходит через сервис повторно.
    func syncMuted(callID: String, muted: Bool) {
        guard !isRunningTests, let uuid = callUUIDs[callID] else { return }
        guard pendingMuteEcho[uuid] == nil, actionState.beginMute(uuid) else { return }
        pendingMuteEcho[uuid] = muted
        let action = CXSetMutedCallAction(call: uuid, muted: muted)
        controller.request(CXTransaction(action: action)) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.actionState.finishMute(uuid)
                if let error {
                    self.pendingMuteEcho.removeValue(forKey: uuid)
                    NexusLog.error("callkit mute: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Приложение потеряло звонок (сброс всех сессий, выход из аккаунта).
    func reset() {
        for callID in Array(callUUIDs.keys) {
            // Тип указан явно: рядом есть второй overload reportEnded с
            // NXCallEndReason (мост NXCallPlatformNotifications), и без
            // уточнения `.remoteEnded` был бы неоднозначен.
            reportEnded(callID: callID, reason: NXCallKitEndReason.remoteEnded)
        }
        forgetAll()
        provider?.invalidate()
        provider = nil
        NXCallAudioSession.shared.callKitDidDeactivate()
    }

    private func dropReport(callID: String, uuid: UUID) {
        guard callUUIDs[callID] == uuid else { return }
        forget(callID: callID, uuid: uuid)
    }

    private static func systemReason(_ reason: NXCallKitEndReason) -> CXCallEndedReason {
        switch reason {
        case .remoteEnded: return .remoteEnded
        case .unanswered: return .unanswered
        case .declined: return .declinedElsewhere
        case .failed: return .failed
        }
    }

    // MARK: - Обработчики делегата (main queue)

    fileprivate func handleStartCallAction(_ action: CXStartCallAction) {
        guard uuidCalls[action.callUUID] != nil else {
            action.fail()
            return
        }
        action.fulfill()
        preparedProvider().reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
    }

    fileprivate func handleAnswerAction(_ action: CXAnswerCallAction) {
        guard let callID = uuidCalls[action.callUUID] else {
            action.fail()
            return
        }
        // Система могла доставить повтор (или пользователь нажал «ответить»
        // и в приложении, и на экране блокировки): второй ответ ничего не
        // меняет, но action всё равно нужно закрыть.
        guard actionState.beginAnswer(action.callUUID) else {
            action.fulfill()
            return
        }
        action.fulfill()
        NXCallService.shared.systemAnswer(callID: callID)
    }

    fileprivate func handleEndAction(_ action: CXEndCallAction) {
        guard let callID = uuidCalls[action.callUUID] else {
            // Звонка уже нет: закрываем action без ошибки, иначе система
            // оставит экран в неопределённом состоянии.
            action.fulfill()
            return
        }
        guard actionState.beginEnd(action.callUUID) else {
            action.fulfill()
            return
        }
        action.fulfill()
        NXCallService.shared.systemEnd(callID: callID)
    }

    fileprivate func handleMuteAction(_ action: CXSetMutedCallAction) {
        guard let callID = uuidCalls[action.callUUID] else {
            action.fail()
            return
        }
        let uuid = action.callUUID
        // Эхо нашего собственного запроса: сервис уже применил состояние до
        // запроса, поэтому ничего не переключаем.
        if pendingMuteEcho[uuid] == action.isMuted {
            pendingMuteEcho.removeValue(forKey: uuid)
            actionState.finishMute(uuid)
            action.fulfill()
            return
        }
        guard actionState.beginMute(uuid) else {
            action.fail()
            return
        }
        NXCallService.shared.systemMute(callID: callID, muted: action.isMuted) { [weak self] success in
            Task { @MainActor in
                self?.actionState.finishMute(uuid)
                if success {
                    action.fulfill()
                } else {
                    action.fail()
                }
            }
        }
    }

    fileprivate func handleAudioActivated() {
        let isVideo = NXCallService.shared.session?.isVideo == true
        NXCallAudioSession.shared.callKitDidActivate(isVideo: isVideo)
        NexusLog.info("callkit: audio session activated")
        NXCallService.shared.systemAudioActivated()
    }

    fileprivate func handleAudioDeactivated() {
        NXCallAudioSession.shared.callKitDidDeactivate()
        NexusLog.info("callkit: audio session deactivated")
        NXCallService.shared.systemAudioDeactivated()
    }

    fileprivate func handleProviderReset() {
        forgetAll()
        NXCallAudioSession.shared.callKitDidDeactivate()
        NXCallService.shared.systemProviderReset()
    }
}

extension NXCallKitManager: CXProviderDelegate {
    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated {
            self.handleProviderReset()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        MainActor.assumeIsolated {
            self.handleStartCallAction(action)
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        MainActor.assumeIsolated {
            self.handleAnswerAction(action)
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        MainActor.assumeIsolated {
            self.handleEndAction(action)
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        MainActor.assumeIsolated {
            self.handleMuteAction(action)
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            self.handleAudioActivated()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            self.handleAudioDeactivated()
        }
    }
}

#else

/// Платформа без CallKit (урезанная iOS-сборка без системного экрана). API
/// повторяет боевой, чтобы общий код звонка собирался без #if в каждом вызове;
/// методы действительно ничего не делают и нигде не выдают себя за системный
/// звонок. Конформанс к NXCallPlatformNotifications, как и у боевого класса,
/// добавляет app-only сборка PlatformIOS/NXCallPlatformIOS.swift.
@MainActor
final class NXCallKitManager {
    static let shared = NXCallKitManager()

    func reportIncoming(callID: String, peerName: String, hasVideo: Bool) -> Bool { false }
    func updateIncoming(callID: String, peerName: String, hasVideo: Bool?) {}
    func reportOutgoing(callID: String, peerName: String, hasVideo: Bool) -> Bool { false }
    func reportConnected(callID: String) {}
    func reportEnded(callID: String, reason: NXCallKitEndReason) {}
    func requestAnswer(callID: String) {
        NXCallService.shared.systemAnswerRequestFailed(callID: callID)
    }
    func syncMuted(callID: String, muted: Bool) {}
    func reset() {}
}

#endif
