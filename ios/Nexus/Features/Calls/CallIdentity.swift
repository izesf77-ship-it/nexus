//
//  CallIdentity.swift
//  NEXUS
//
//  Кто изображён на другом конце звонка — с точки зрения ЭТОГО аккаунта.
//
//  Общий слой звонка (ios/Nexus/CallsCore/NXCallService.swift) — единственный
//  владелец состояния звонка, но его `session.peer` может прийти из
//  WS-события, VoIP-push или REST. Серверный контракт viewer-relative
//  (`internal/mvp/calls.go`, callPeer): принимающий видит инициатора, а
//  инициатор — вызываемого. Ошибка в этом контракте (или старый сервер) один
//  раз уже показывала принимающему его собственный профиль как звонящего.
//
//  Этот файл — iOS-слой защиты, который не меняет общий state machine:
//    * проверяет профиль из события/REST относительно `me` и `initiator_id`;
//    * никогда не отдаёт UI/CallKit профиль самого зрителя;
//    * пока личность не доказана, оставляет нейтральную подпись
//      («Входящий звонок» в приложении, «NEXUS» на системном экране);
//    * догружает инициатора через GET /v1/calls/{id} и обновляет имя,
//      аватар, галочку и CallKit-метку, когда сервер подтвердил профиль;
//    * сохраняет установленного инициатора через accept/end — экран не
//      меняет «звонящего» на середине звонка.
//
//  Почему не в CallsCore: файл app-only (Combine/CallKit-метки), Android
//  собирает общий слой без него; проверка того же контракта на Android —
//  отдельная задача. Никакой второй машины состояний здесь нет: gate только
//  наблюдает за NXCallService через NXCallStateObserving.
//

import Foundation
import Combine

// MARK: - Зритель

/// Кто смотрит на звонок: id, имя и username подтверждённого аккаунта.
/// Сравнение идёт по id (если он есть), username — только запасной признак;
/// по display name личность не доказывается (тёзки существуют).
struct NXCallIdentityViewer: Equatable {
    let id: String?
    let name: String
    let username: String

    init(id: String?, name: String = "", username: String = "") {
        self.id = id
        self.name = name
        self.username = username
    }

    var isKnown: Bool {
        if let id, !id.isEmpty { return true }
        return !name.isEmpty || !username.isEmpty
    }
}

// MARK: - Политика подписей

/// Чистая политика (без сети, CallKit и состояния) — поэтому проверяется
/// юнит-тестами без системного экрана.
enum NXCallIdentityPolicy {
    /// Нейтральная подпись в приложении, пока личность не подтверждена.
    static let neutralTitle = "Входящий звонок"
    /// Нейтральная метка CallKit: бренд, а не чужой профиль. До ответа
    /// GET /v1/calls/{id} системный экран показывает «NEXUS».
    static let neutralCallKitLabel = "NEXUS"

    static var neutralPeer: NXCallPeer { NXCallPeer(name: "") }

    /// Заглушки, которые `NXCallPeer.displayName`/слой звонка подставляют
    /// вместо неизвестного имени. Это не личность: в CallKit они тоже должны
    /// выглядеть нейтрально, иначе «Собеседник» станет чьим-то именем.
    private static let placeholderNames: Set<String> = [
        "собеседник", "nexus", "входящий звонок",
    ]

    /// Профиль — это сам зритель? id решает, если он есть хотя бы у одной
    /// стороны; иначе сверяем username, подтверждённый сервером.
    static func isSelf(peer: NXCallPeer, viewer: NXCallIdentityViewer) -> Bool {
        if let viewerID = viewer.id, !viewerID.isEmpty,
           let peerID = peer.userID, !peerID.isEmpty {
            return peerID == viewerID
        }
        let username = normalize(peer.username)
        return !username.isEmpty && username == normalize(viewer.username)
    }

    /// Подпись/метка совпадает с именем или username зрителя. Это последний
    /// рубеж для CallKit, когда id профиля уже потерян: лучше нейтральная
    /// метка, чем собственное имя в качестве звонящего.
    static func isSelfName(_ candidate: String, viewer: NXCallIdentityViewer) -> Bool {
        let value = normalize(candidate)
        guard !value.isEmpty else { return false }
        let name = normalize(viewer.name)
        if !name.isEmpty, value == name { return true }
        let username = normalize(viewer.username)
        if !username.isEmpty, value == username || value == "@" + username { return true }
        return false
    }

    /// Метка звонящего для CallKit (localizedCallerName). Инициатор, а не
    /// «я»; при отсутствии доказательств — нейтральная метка.
    static func incomingLabel(resolved: NXCallPeer?,
                              proposed: String,
                              viewer: NXCallIdentityViewer) -> String {
        if let resolved, resolved.isKnownName, !isSelf(peer: resolved, viewer: viewer) {
            return resolved.displayName
        }
        let trimmed = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !isPlaceholder(trimmed),
              !isSelfName(trimmed, viewer: viewer) else {
            return neutralCallKitLabel
        }
        return trimmed
    }

    /// remoteHandle входящего: стабильный признак человека (username), а не
    /// подпись, которая меняется после догрузки профиля. CallKit API не знает
    /// фото звонящего, поэтому аватар обновляет только SwiftUI-слой.
    static func incomingHandle(resolved: NXCallPeer?,
                               proposed: String,
                               viewer: NXCallIdentityViewer) -> String {
        if let resolved, !isSelf(peer: resolved, viewer: viewer) {
            let username = resolved.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !username.isEmpty { return username }
            if resolved.isKnownName { return resolved.displayName }
        }
        let trimmed = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !isPlaceholder(trimmed),
              !isSelfName(trimmed, viewer: viewer) else {
            return neutralCallKitLabel
        }
        return trimmed
    }

    /// Исходящий: на другом конце вызываемый. Собственный профиль сюда
    /// попасть не должен даже при испорченном чате.
    static func outgoingLabel(resolved: NXCallPeer?,
                              proposed: String,
                              viewer: NXCallIdentityViewer) -> String {
        if let resolved, resolved.isKnownName, !isSelf(peer: resolved, viewer: viewer) {
            return resolved.displayName
        }
        let trimmed = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !isPlaceholder(trimmed),
              !isSelfName(trimmed, viewer: viewer) else {
            return neutralCallKitLabel
        }
        return trimmed
    }

    /// remoteHandle исходящего — то, что человек видит в системном экране и
    /// истории вызовов. Для исходящего CallKit не обновляет имя отдельно,
    /// поэтому берём имя вызываемого, а username — только запасной вариант.
    static func outgoingHandle(resolved: NXCallPeer?,
                               proposed: String,
                               viewer: NXCallIdentityViewer) -> String {
        if let resolved, !isSelf(peer: resolved, viewer: viewer) {
            if resolved.isKnownName { return resolved.displayName }
            let username = resolved.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !username.isEmpty { return username }
        }
        return outgoingLabel(resolved: nil, proposed: proposed, viewer: viewer)
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isPlaceholder(_ value: String) -> Bool {
        placeholderNames.contains(normalize(value))
    }
}

// MARK: - Результат проверки профиля

/// Итог одного REST-запроса профиля (для тестов и внутренней диагностики).
enum NXCallIdentityResolution: Equatable {
    /// Сервер подтвердил инициатора; профиль применён.
    case resolved(NXCallPeer)
    /// Сервер ответил противоречивым профилем; показана нейтральная подпись.
    case rejected(NXCallPeerIssue)
    /// Сеть/сервер подвели: можно повторить.
    case retryable
    /// Нет зрителя, источника профиля или звонок уже не тот.
    case unavailable
}

/// Источник профиля звонка. Продакшн — `APIClient.call(id:)`; тесты
/// подставляют замыкание, чтобы проверить обновление аватара/имени и
/// нейтральный fallback без сети.
typealias NXCallIdentityFetcher = (String) async throws -> APICall

// MARK: - Gate

/// iOS-защита личности звонящего. Единственная точка, через которую UI и
/// CallKit получают имя другого участника. Состояние звонка не дублирует:
/// наблюдает за NXCallService, а разрешённый профиль держит отдельно.
@MainActor
final class NXCallIdentityGate: ObservableObject {
    static let shared = NXCallIdentityGate()

    // MARK: Наблюдаемое состояние

    /// Проверенный профиль по call_id. nil — личность не подтверждена,
    /// подпись обязана быть нейтральной.
    @Published private(set) var resolvedPeers: [String: NXCallPeer] = [:]
    /// call_id, для которых сервер/сессия дали противоречивый профиль
    /// (peer == me или peer ≠ initiator). Пока флаг стоит, имя не показываем.
    @Published private(set) var neutralCallIDs: Set<String> = []
    /// Последняя диагностическая причина (тесты/лог, не UI).
    private(set) var lastIssue: NXCallPeerIssue?

    // MARK: Внутреннее

    private(set) var viewer = NXCallIdentityViewer(id: nil)
    private var fetcher: NXCallIdentityFetcher?
    private weak var service: NXCallService?
    private var enrichment: [String: Task<Void, Never>] = [:]
    /// initiator_id из события/REST: нужен, чтобы поймать входящий профиль,
    /// который не совпадает с настоящим инициатором.
    private var initiatorByCallID: [String: String] = [:]
    /// VoIP-push, пришедшие до входа/подключения сессии: профиль догрузится,
    /// как только появится зритель.
    private var pendingVoIPCallIDs: Set<String> = []
    private var loggedIssues: Set<String> = []
    private var started = false

    private init() {}

    // MARK: - Подключение к сессии

    /// Вызывается из NexusApp на каждом attach к живой сессии. Идемпотентно:
    /// повторный вход/refresh не плодит слушателей и не сбрасывает активный
    /// звонок. `service: nil` — только для тестов, где нет живого сервиса.
    func configure(api: APIClient?, me: APIUser?, service: NXCallService?) {
        let nextViewer = NXCallIdentityViewer(id: me?.id,
                                              name: me?.displayName ?? "",
                                              username: me?.username ?? "")
        if started, viewer.id != nextViewer.id {
            // Смена аккаунта: профили прошлой сессии не имеют права перейти
            // в новую и стать чьим-то «звонящим».
            clearCallState()
            loggedIssues.removeAll()
            lastIssue = nil
        }
        viewer = nextViewer
        if let api {
            fetcher = { callID in try await api.call(id: callID) }
        }
        if let service {
            if self.service !== service {
                self.service?.removeStateListener(self)
                self.service = service
            }
            service.addStateListener(self)
        }
        started = true
        evaluateSession()
        guard nextViewer.id != nil, !pendingVoIPCallIDs.isEmpty else { return }
        let pending = pendingVoIPCallIDs
        pendingVoIPCallIDs.removeAll()
        for callID in pending {
            scheduleEnrich(callID: callID, delay: 0)
        }
    }

    /// Выход из аккаунта: всё, что относилось к прошлой сессии, забывается.
    func reset() {
        clearCallState()
        service?.removeStateListener(self)
        service = nil
        fetcher = nil
        viewer = NXCallIdentityViewer(id: nil)
        started = false
        lastIssue = nil
        loggedIssues.removeAll()
    }

    /// Тестовый/встроенный источник профиля. Продакшн-путь всегда идёт через
    /// APIClient.call(id:); nil — REST недоступен.
    func installProfileFetcher(_ fetcher: NXCallIdentityFetcher?) {
        self.fetcher = fetcher
    }

    // MARK: - Входящие сигналы

    /// WS-событие звонка. Для call.invite сразу проверяется профиль: если
    /// сервер прислал противоречие, имя не попадёт ни в UI, ни в CallKit.
    func noteRealtimeEvent(type: String, call: APICall, fallbackChat: APIChat?) {
        guard started else { return }
        if type == "call.invite" {
            if let viewerID = viewer.id, !viewerID.isEmpty, call.initiatorId == viewerID {
                // Fan-out call.invite получают и свои устройства инициатора:
                // это зеркало собственного исходящего, а не входящий звонок.
                return
            }
            adopt(call: call, fallbackChat: fallbackChat, allowEnrich: true)
            return
        }
        // accept/reject/cancel/end не обнуляют уже установленного инициатора:
        // поздний пейлоад может только уточнить профиль.
        adopt(call: call, fallbackChat: fallbackChat, allowEnrich: false)
    }

    /// VoIP-push не несёт личности (ADR-0009): сначала нейтральная подпись,
    /// затем GET /v1/calls/{id}. Если аккаунт ещё не восстановлен (холодный
    /// старт/нет входа), запрос откладывается до configure().
    func noteVoIPPush(callID: String) {
        guard !callID.isEmpty else { return }
        guard started, viewer.id != nil else {
            pendingVoIPCallIDs.insert(callID)
            return
        }
        scheduleEnrich(callID: callID, delay: 0)
    }

    // MARK: - Отображение

    /// Единственная точка выбора профиля для экранов звонка. Чистая: ничего
    /// не меняет и не ходит в сеть (вызывается из body SwiftUI).
    func peerForDisplay(_ peer: NXCallPeer?,
                        callID: String?,
                        isCaller: Bool) -> NXCallPeer {
        guard let peer else { return NXCallIdentityPolicy.neutralPeer }
        // Без подтверждённого зрителя нельзя доказать, что профиль — не он
        // сам. Нейтральная подпись честнее догадки.
        guard viewer.isKnown else { return NXCallIdentityPolicy.neutralPeer }
        if let callID, !callID.isEmpty {
            // Для входящего проверенный инициатор важнее любого session.peer:
            // он переживает accept/end и не даёт подменить звонящего.
            if !isCaller, let resolved = resolvedPeers[callID],
               !NXCallIdentityPolicy.isSelf(peer: resolved, viewer: viewer) {
                return resolved
            }
            if neutralCallIDs.contains(callID) {
                return NXCallIdentityPolicy.neutralPeer
            }
            if !isCaller,
               let initiator = initiatorByCallID[callID], !initiator.isEmpty,
               let peerID = peer.userID, !peerID.isEmpty, peerID != initiator {
                return NXCallIdentityPolicy.neutralPeer
            }
        }
        if NXCallIdentityPolicy.isSelf(peer: peer, viewer: viewer) {
            return NXCallIdentityPolicy.neutralPeer
        }
        guard peer.isKnownName else { return NXCallIdentityPolicy.neutralPeer }
        return peer
    }

    // MARK: - CallKit-метки

    /// Метка входящего (инициатор). Нейтральная, пока профиль не подтверждён.
    func callKitIncomingLabel(proposed: String, callID: String) -> String {
        guard viewer.isKnown else { return NXCallIdentityPolicy.neutralCallKitLabel }
        if let trusted = trustedIncomingPeer(callID: callID) {
            return NXCallIdentityPolicy.incomingLabel(resolved: trusted,
                                                      proposed: proposed,
                                                      viewer: viewer)
        }
        if neutralCallIDs.contains(callID) {
            return NXCallIdentityPolicy.neutralCallKitLabel
        }
        return NXCallIdentityPolicy.incomingLabel(resolved: nil,
                                                  proposed: proposed,
                                                  viewer: viewer)
    }

    /// remoteHandle входящего выбирается один раз при отчёте и дальше не
    /// меняется (updateIncoming имени handle не трогает).
    func callKitIncomingHandle(proposed: String, callID: String) -> String {
        guard viewer.isKnown else { return NXCallIdentityPolicy.neutralCallKitLabel }
        if neutralCallIDs.contains(callID), trustedIncomingPeer(callID: callID) == nil {
            return NXCallIdentityPolicy.neutralCallKitLabel
        }
        return NXCallIdentityPolicy.incomingHandle(resolved: trustedIncomingPeer(callID: callID),
                                                   proposed: proposed,
                                                   viewer: viewer)
    }

    /// Метка исходящего (вызываемый).
    func callKitOutgoingLabel(proposed: String, callID: String) -> String {
        NXCallIdentityPolicy.outgoingLabel(resolved: outgoingPeer(callID: callID),
                                           proposed: proposed,
                                           viewer: viewer)
    }

    /// remoteHandle исходящего — вызываемый; в системном экране Callee — это
    /// и есть отображаемое имя.
    func callKitOutgoingHandle(proposed: String, callID: String) -> String {
        NXCallIdentityPolicy.outgoingHandle(resolved: outgoingPeer(callID: callID),
                                            proposed: proposed,
                                            viewer: viewer)
    }

    /// Новое имя после догрузки REST. nil — обновлять нельзя: сервер/сессия
    /// дали сам профиль зрителя, и системный экран обязан остаться нейтральным.
    func callKitUpdatedLabel(proposed: String, callID: String) -> String? {
        if let trusted = trustedIncomingPeer(callID: callID) {
            return NXCallIdentityPolicy.incomingLabel(resolved: trusted,
                                                      proposed: proposed,
                                                      viewer: viewer)
        }
        if neutralCallIDs.contains(callID) { return nil }
        let label = NXCallIdentityPolicy.incomingLabel(resolved: nil,
                                                       proposed: proposed,
                                                       viewer: viewer)
        // Нейтральная метка не нуждается в «обновлении»: остаёмся neutral.
        return label == NXCallIdentityPolicy.neutralCallKitLabel ? nil : label
    }

    // MARK: - Разрешение профиля через REST

    /// Один запрос профиля и его применение. Внутренний (не private), чтобы
    /// тест мог проверить обновление CallKit/UI без сети через
    /// installProfileFetcher.
    @discardableResult
    func resolveNow(callID: String) async -> NXCallIdentityResolution {
        guard started, let viewerID = viewer.id, !viewerID.isEmpty else { return .unavailable }
        guard let fetcher else { return .unavailable }
        guard isCurrentSession(callID) else { return .unavailable }
        do {
            let call = try await fetcher(callID)
            guard started, isCurrentSession(callID) else { return .unavailable }
            if !call.initiatorId.isEmpty {
                initiatorByCallID[callID] = call.initiatorId
            }
            let result = call.viewerRelativePeer(viewerID: viewerID)
            guard let user = result.peer else {
                let issue = result.issue ?? .missingPeer
                markNeutral(callID, issue)
                return .rejected(issue)
            }
            let peer = NXCallPeer(user: user, fallbackName: "")
            resolvedPeers[callID] = peer
            neutralCallIDs.remove(callID)
            // На системном экране меняем только имя из проверенного профиля;
            // avatar/verified обновляет SwiftUI через resolvedPeers.
            NXCallKitManager.shared.updateIncoming(callID: callID,
                                                   peerName: peer.displayName,
                                                   hasVideo: call.kind == .video)
            NexusLog.info("call identity: initiator profile resolved")
            return .resolved(peer)
        } catch {
            NXCallLog.error("call identity: REST failed \(safeErrorCode(error))")
            return .retryable
        }
    }

    // MARK: - Наблюдение за сессией

    func callServiceDidChangeState(_ service: NXCallService) {
        evaluateSession()
    }

    private func evaluateSession() {
        guard started, let service else { return }
        guard let session = service.session, let callID = session.callID, !callID.isEmpty else {
            if service.phase == .idle {
                clearCallState()
            }
            return
        }
        if service.phase == .idle {
            // Переходный момент: новый session уже выставлен, фаза ещё idle
            // (beginIncoming/startCall). Профиль, проверенный по событию до
            // этого, нельзя потерять: CallKit отчёт идёт сразу после смены
            // фазы, и он должен получить уже проверенного инициатора.
            // Реальная уборка произойдёт следующим notify, когда session
            // станет nil (dismiss/reset).
            return
        }
        switch service.phase {
        case .outgoing, .incoming, .connecting, .active:
            if session.isCaller {
                // Исходящий: на другом конце вызываемый. Профиль приходит из
                // открытого чата; self-профиль здесь — ошибка, имя не наше.
                if NXCallIdentityPolicy.isSelf(peer: session.peer, viewer: viewer) {
                    markNeutral(callID, .peerIsViewer)
                }
                return
            }
            if let resolved = resolvedPeers[callID],
               !NXCallIdentityPolicy.isSelf(peer: resolved, viewer: viewer) {
                return
            }
            if NXCallIdentityPolicy.isSelf(peer: session.peer, viewer: viewer) {
                markNeutral(callID, .peerIsViewer)
                scheduleEnrich(callID: callID, delay: 0)
                return
            }
            if let initiator = initiatorByCallID[callID], !initiator.isEmpty,
               let peerID = session.peer.userID, !peerID.isEmpty, peerID != initiator {
                markNeutral(callID, .peerNotInitiator)
                scheduleEnrich(callID: callID, delay: 0)
                return
            }
            if !session.peer.isKnownName {
                // Общий слой тоже догружает профиль. Своя страховка нужна,
                // когда он не подключён к сессии (VoIP-push до входа) или
                // REST вернул противоречие.
                scheduleEnrich(callID: callID, delay: 2.0)
            }
        case .failed, .ended:
            // Личность уже не изменится; карточка/экран ошибки показывают
            // только то, что успели подтвердить.
            break
        case .idle:
            // Сюда не попадаем: idle с уже выставленным session обработан выше
            // (переходный момент), а закрытие карточки приходит с session == nil
            // и чистит состояние в guard-ветке.
            break
        }
    }

    // MARK: - Внутреннее: профиль

    private func adopt(call: APICall, fallbackChat: APIChat?, allowEnrich: Bool) {
        if !call.initiatorId.isEmpty {
            initiatorByCallID[call.id] = call.initiatorId
        }
        let result = call.viewerRelativePeer(viewerID: viewer.id)
        if let user = result.peer {
            let peer = NXCallPeer(user: user, fallbackName: "")
            if resolvedPeers[call.id] != peer {
                resolvedPeers[call.id] = peer
            }
            neutralCallIDs.remove(call.id)
            return
        }
        if call.peer != nil {
            // Присланный профиль противоречит контракту: подпись нейтральная,
            // пока REST не подтвердит инициатора.
            markNeutral(call.id, result.issue ?? .missingPeer)
            if allowEnrich, isIncomingEvent(call) {
                scheduleEnrich(callID: call.id, delay: 0)
            }
            return
        }
        if result.issue == .noViewer { return }
        // Профиля нет вовсе. Имя не выдумываем: берём проверенный профиль
        // собеседника из личного чата (он с сервера), иначе спрашиваем REST.
        if let fallbackChat, fallbackChat.type == "direct" {
            let chatPeer = NXCallPeer(chat: fallbackChat)
            if chatPeer.isKnownName, chatPeer.isResolved,
               !NXCallIdentityPolicy.isSelf(peer: chatPeer, viewer: viewer) {
                resolvedPeers[call.id] = chatPeer
                return
            }
        }
        if allowEnrich, isIncomingEvent(call) {
            scheduleEnrich(callID: call.id, delay: 0)
        }
    }

    private func isIncomingEvent(_ call: APICall) -> Bool {
        call.isIncomingCall(for: viewer.id)
    }

    /// Профиль инициатора, который можно показывать: проверенный overlay или
    /// session.peer, если это входящий и профиль не self/не третий человек.
    private func trustedIncomingPeer(callID: String) -> NXCallPeer? {
        guard viewer.isKnown else { return nil }
        if let resolved = resolvedPeers[callID],
           !NXCallIdentityPolicy.isSelf(peer: resolved, viewer: viewer) {
            return resolved
        }
        guard let service, let session = service.session, session.callID == callID,
              !session.isCaller, service.phase.isLive else { return nil }
        let peer = session.peer
        guard peer.isKnownName,
              !NXCallIdentityPolicy.isSelf(peer: peer, viewer: viewer) else { return nil }
        if let initiator = initiatorByCallID[callID], !initiator.isEmpty,
           let peerID = peer.userID, !peerID.isEmpty, peerID != initiator {
            return nil
        }
        return peer
    }

    private func outgoingPeer(callID: String) -> NXCallPeer? {
        guard let service, let session = service.session, session.callID == callID,
              session.isCaller, session.peer.isKnownName,
              !NXCallIdentityPolicy.isSelf(peer: session.peer, viewer: viewer) else { return nil }
        return session.peer
    }

    private func isCurrentSession(_ callID: String) -> Bool {
        guard let service else { return true }
        guard let session = service.session, session.callID == callID else { return false }
        return service.phase.isLive
    }

    // MARK: - Внутреннее: сеть

    /// Догрузка профиля с повторами: REST может ответить «ещё нет peer», пока
    /// сервер догоняет событие. Три попытки покрывают окно в несколько секунд;
    /// имя не выдумывается ни на одной из них.
    private func scheduleEnrich(callID: String, delay: TimeInterval) {
        guard !callID.isEmpty else { return }
        guard fetcher != nil else { return }
        guard enrichment[callID] == nil else { return }
        enrichment[callID] = Task { [weak self] in
            guard let self else { return }
            var attempt = 0
            var wait = max(0, delay)
            while !Task.isCancelled {
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    if Task.isCancelled { break }
                }
                let resolution = await self.resolveNow(callID: callID)
                switch resolution {
                case .resolved, .unavailable:
                    self.enrichment[callID] = nil
                    return
                case .rejected, .retryable:
                    attempt += 1
                    if attempt >= 3 {
                        self.enrichment[callID] = nil
                        return
                    }
                    wait = min(8, 1.5 * Double(attempt))
                }
            }
            self.enrichment[callID] = nil
        }
    }

    private func markNeutral(_ callID: String, _ issue: NXCallPeerIssue) {
        neutralCallIDs.insert(callID)
        lastIssue = issue
        let key = "\(callID):\(issue.rawValue)"
        if loggedIssues.insert(key).inserted {
            // Только код причины и opaque call_id: ни имён, ни username.
            NXCallLog.error("call identity: refused \(issue.rawValue) for call \(callID); neutral label")
        }
    }

    private func safeErrorCode(_ error: Error) -> String {
        if let apiError = error as? APIError { return apiError.code }
        if let urlError = error as? URLError { return "url_\(urlError.code.rawValue)" }
        return "other"
    }

    private func clearCallState() {
        for task in enrichment.values { task.cancel() }
        enrichment.removeAll()
        resolvedPeers.removeAll()
        neutralCallIDs.removeAll()
        initiatorByCallID.removeAll()
        pendingVoIPCallIDs.removeAll()
    }
}

// MARK: - Наблюдатель общего слоя

extension NXCallIdentityGate: NXCallStateObserving {}
