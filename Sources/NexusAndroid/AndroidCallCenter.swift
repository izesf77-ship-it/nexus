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
//  `call.*` (у Android ещё нет общего realtime-слоя), live-роутинг MLS-конвертов
//  ключа звонка в `MLSChat` (иначе во время звонка они не дошли бы до сервиса:
//  переписка на Android читается через REST) и история звонков для профиля.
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
    /// Общий NXCallService реально подключён к текущей сессии (`attach` прошёл
    /// после аутентификации). Пока false, кнопки звонка не должны выглядеть
    /// готовыми, а прямой вызов честно проваливается внутри сервиса.
    private(set) var isCallServiceReady = false

    // MARK: - Служебное

    private var bound = false
    private var appSession: Session?
    private var realtime: RealtimeClient?

    var isPresenting: Bool { phase != .idle }

    /// Можно ли показывать кнопки звонка активными. `false` до конца
    /// аутентификации/attach и на время выхода, а также во время другого
    /// звонка или сетевого запроса.
    var canStartCalls: Bool {
        isCallServiceReady && !isPresenting && !isWorking
    }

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

    /// Отписывает UI от общего сервиса при выходе из аккаунта. Вызывается ДО
    /// `NXCallService.detach()`: экран выхода не должен получать колбэки от
    /// сервиса, который гасит звонок прошлой сессии. Идемпотентно.
    @MainActor
    func unbind() {
        stopRealtime()
        NXCallService.shared.removeStateListener(self)
        bound = false
        appSession = nil
        phase = .idle
        session = nil
        failure = nil
        isWorking = false
        canRetry = false
        elapsed = 0
        history = []
        isHistoryLoading = false
        isCallServiceReady = false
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
        // Готовность звонков — только после attach: до него transport nil и
        // сервис fail-closed. Флаг наблюдаемый, поэтому кнопки звонка
        // обновляются вместе с состоянием сервиса.
        isCallServiceReady = service.isAttached
    }

    // MARK: - Realtime: входящие звонки и удалённые терминальные события

    /// Поднимает WS-поток событий и передаёт `call.*` в общий сервис. Без
    /// этого входящий звонок и ответ собеседника не дошли бы до Android-клиента
    /// (у Android-приложения пока нет собственного realtime-слоя). Остальные
    /// события здесь игнорируются: переписка на Android читается через REST.
    @MainActor
    func startRealtime(api: APIClient) {
        guard realtime == nil else { return }
        // WS событий звонка имеет смысл только для подключённой сессии.
        // Вызывается из wiring сразу после attach, до phase = .signedIn.
        guard appSession != nil else { return }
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
        // Событие, пришедшее после выхода, не относится к текущей сессии:
        // call.invite/сессия звонка не должны оживать в signedOut-состоянии.
        guard let appSession, appSession.phase == .signedIn else { return }
        // Пейлоад — APICall без LiveKit-токена (outbox долговечный): токен
        // берётся REST-запросом уже внутри NXCallService.
        if event.type.hasPrefix("call."), let call = event.call {
            NXCallService.shared.handleRealtimeEvent(type: event.type,
                                                     call: call,
                                                     fallbackChat: fallbackChat(for: call))
            return
        }
        await routeLiveCallKeyPayload(event)
    }

    /// NXEK-конверт ключа звонка едет обычным MLS-сообщением в чат звонка
    /// (docs/calls/E2EE.md §5.1). Android читает переписку через REST, а экран
    /// звонка перекрывает чат, поэтому без этого live-роутинга конверт не
    /// дошёл бы до MLSChat/`NXCallService` до конца разговора — handshake
    /// всегда падал бы по таймауту. Здесь нет обработки ключей: сообщение
    /// отдаётся в `MLSChat.decode`, который сам направляет NXEK в call-слой
    /// (хуки ставит `NXCallService.attach`), а обычные сообщения сохраняет
    /// `Session.ingestLiveCallMessage`.
    ///
    /// Роутим только сообщения MLS-чата текущего звонка и только пока звонок
    /// жив (входящий/исходящий/соединение/разговор): чужая переписка идёт
    /// прежним REST-путём и не расходует MLS-ключи в обход экрана чата.
    @MainActor
    private func routeLiveCallKeyPayload(_ event: RealtimeEvent) async {
        guard let payload = event.payload, let appSession else { return }
        let chatID = event.chatId ?? payload.chatId
        guard !chatID.isEmpty,
              let callChatID = NXCallService.shared.session?.chatID,
              callChatID == chatID else { return }
        switch NXCallService.shared.phase {
        case .incoming, .outgoing, .connecting, .active:
            await appSession.ingestLiveCallMessage(payload, chatId: chatID)
        case .idle, .ended, .failed:
            return
        }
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
