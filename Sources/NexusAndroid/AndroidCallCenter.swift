//
//  AndroidCallCenter.swift
//  NexusAndroid
//
//  Мост между общим NXCallService (NexusCallCore) и SwiftUI-экранами Android.
//
//  На iOS SwiftUI наблюдает за сервисом через Combine (`@ObservedObject`: у
//  NXCallService есть objectWillChange). В Swift SDK для Android Combine нет,
//  поэтому UI подписывается на NXCallStateObserving и перерисовывается по
//  @Observable-адаптеру — ровно так, как описано в
//  ios/Nexus/CallsCore/README.md («Наблюдение за состоянием»).
//
//  Здесь НЕТ второго состояния звонка: все поля — копия наблюдаемых полей
//  сервиса (фаза/сессия/ошибка/работа/таймер), действия — прямой вызов
//  NXCallService. Единственная собственная работа: приём-передача WS-событий
//  `call.*` (у Android ещё нет общего realtime-слоя) и история звонков для
//  экрана профиля.
//

import Foundation
import Observation
import NexusCore
import NexusCallCore

@Observable
final class AndroidCallCenter: NXCallStateObserving {
    static let shared = AndroidCallCenter()

    // MARK: - Наблюдаемое состояние (копия NXCallService)

    private(set) var phase: NXCallPhase = .idle
    private(set) var session: NXCallSession?
    private(set) var failure: NXCallFailure?
    private(set) var isWorking = false
    private(set) var canRetry = false
    private(set) var elapsed: TimeInterval = 0
    private(set) var history: [APICall] = []
    private(set) var isHistoryLoading = false

    // MARK: - Служебное

    private var bound = false
    private var appSession: Session?
    private var realtime: RealtimeClient?

    var isPresenting: Bool { phase != .idle }

    var isMuted: Bool { session?.isMuted ?? false }
    var isSpeakerOn: Bool { session?.isSpeakerOn ?? false }
    var isCameraOn: Bool { session?.isCameraOn ?? false }
    var isE2EE: Bool { session?.isE2EE ?? false }
    var peerName: String { session?.peer.displayName ?? "Собеседник" }

    // MARK: - Подключение к общему сервису

    /// Подписывает UI на единственный владелец фазы звонка. Идемпотентно:
    /// повторный вход в аккаунт не добавляет второго слушателя.
    @MainActor
    func bind(to session: Session) {
        appSession = session
        guard !bound else {
            syncFromService()
            return
        }
        NXCallService.shared.addStateListener(self)
        bound = true
        syncFromService()
    }

    /// Колбэк общего сервиса (NXCallStateObserving). Приходит на главном
    /// акторе после каждого изменения наблюдаемого состояния.
    @MainActor
    func callServiceDidChangeState(_ service: NXCallService) {
        copyState(from: service)
    }

    @MainActor
    private func syncFromService() {
        copyState(from: NXCallService.shared)
    }

    @MainActor
    private func copyState(from service: NXCallService) {
        phase = service.phase
        session = service.session
        failure = service.failure
        isWorking = service.isWorking
        canRetry = service.canRetry
        elapsed = service.elapsed
    }

    // MARK: - Realtime: входящие звонки и удалённые терминальные события

    /// Поднимает WS-поток событий и передаёт `call.*` в общий сервис. Без
    /// этого входящий звонок и ответ собеседника не дошли бы до Android-клиента
    /// (у Android-приложения пока нет собственного realtime-слоя). Остальные
    /// события здесь игнорируются: переписка на Android читается через REST.
    @MainActor
    func startRealtime(api: APIClient) {
        guard realtime == nil else { return }
        let client = RealtimeClient(api: api)
        realtime = client
        client.start { [weak self] event in
            guard let self else { return }
            await self.applyRealtime(event)
        } onConnectionChange: { _ in }
    }

    @MainActor
    func stopRealtime() {
        realtime?.stop()
        realtime = nil
    }

    @MainActor
    private func applyRealtime(_ event: RealtimeEvent) async {
        // Пейлоад — APICall без LiveKit-токена (outbox долговечный): токен
        // берётся REST-запросом уже внутри NXCallService.
        guard event.type.hasPrefix("call."), let call = event.call else { return }
        NXCallService.shared.handleRealtimeEvent(type: event.type,
                                                 call: call,
                                                 fallbackChat: fallbackChat(for: call))
    }

    @MainActor
    private func fallbackChat(for call: APICall) -> APIChat? {
        guard let session = appSession else { return nil }
        if let open = session.openChat, open.id == call.chatId { return open }
        return session.chats.first { $0.id == call.chatId }
    }

    // MARK: - Действия (все — один вызов общего сервиса)

    /// Исходящий звонок из открытого диалога. Сервер — арбитр: клиент не
    /// изображает звонок до ответа сервера.
    @MainActor
    func startAudioCall(chat: APIChat) {
        NXCallService.shared.startCall(chat: chat, kind: .audio)
    }

    @MainActor
    func startVideoCall(chat: APIChat) {
        NXCallService.shared.startCall(chat: chat, kind: .video)
    }

    /// Перезвонить из истории: сначала ищем открытый/известный чат, иначе
    /// звонок из профиля (сервер сам создаст/найдёт диалог).
    @MainActor
    func callBack(_ call: APICall) {
        if let session = appSession,
           let chat = session.chats.first(where: { $0.id == call.chatId }) {
            NXCallService.shared.startCall(chat: chat, kind: call.kind)
            return
        }
        if let peer = call.peer {
            NXCallService.shared.startCall(with: peer, kind: call.kind, existingChat: nil)
        }
    }

    @MainActor
    func accept() {
        NXCallService.shared.acceptIncoming()
    }

    @MainActor
    func reject() {
        NXCallService.shared.rejectIncoming()
    }

    /// Завершение текущего звонка в зависимости от фазы: звонит — отмена,
    /// идёт — end. Одна кнопка на всех экранах.
    @MainActor
    func hangup() {
        switch phase {
        case .outgoing:
            NXCallService.shared.cancelOutgoing()
        case .incoming:
            NXCallService.shared.rejectIncoming()
        case .connecting, .active:
            NXCallService.shared.endActiveCall()
        case .ended, .failed:
            NXCallService.shared.dismiss()
        case .idle:
            break
        }
    }

    @MainActor
    func dismiss() {
        NXCallService.shared.dismiss()
    }

    @MainActor
    func retry() {
        NXCallService.shared.retry()
    }

    @MainActor
    func toggleMute() {
        NXCallService.shared.toggleMute()
    }

    @MainActor
    func toggleSpeaker() {
        NXCallService.shared.toggleSpeaker()
    }

    @MainActor
    func toggleCamera() {
        NXCallService.shared.toggleCamera()
    }

    @MainActor
    func flipCamera() {
        NXCallService.shared.flipCamera()
    }

    // MARK: - История звонков

    /// `GET /v1/calls/history` через общий сервис. Токенов медиа в истории нет
    /// по контракту: «перезвонить» — это новый create, а не оживление старого.
    @MainActor
    func loadHistory() async {
        guard !isHistoryLoading else { return }
        isHistoryLoading = true
        history = await NXCallService.shared.loadHistory(limit: 20)
        isHistoryLoading = false
    }
}
