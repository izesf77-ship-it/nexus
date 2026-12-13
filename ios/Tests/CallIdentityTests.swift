//
//  CallIdentityTests.swift
//  NexusTests
//
//  Личность звонящего на iOS: контракт viewer-relative peer, нейтральная
//  подпись, обновление профиля после REST, CallKit-метки и прочитанность.
//
//  Почему это нужно: сервер отдаёт `Call.Peer` относительно смотрящего
//  (`internal/mvp/calls.go`, callPeer). Ошибка «принимающий видит в peer
//  самого себя» показывала человеку его собственный профиль как звонящего.
//  iOS-слой не имеет права это показывать даже при регрессии сервера:
//    * профиль зрителя и «не тот инициатор» отвергаются (guard);
//    * пока GET /v1/calls/{id} не подтвердил инициатора — нейтральная
//      подпись «Входящий звонок» в приложении и «NEXUS» в CallKit;
//    * подтверждённый инициатор переживает accept/end и обновляет
//      имя/аватар/галочку;
//    * прочитанность двигает только серверный last_read_seq, а локальный
//      маркер не может заблокировать повторную отправку.
//
//  Сеть и CallKit в тестовом хосте не поднимаются: профиль подставляется
//  installProfileFetcher, CallKit-метки — чистые функции gate/policy.
//

import Foundation
import XCTest
@testable import Nexus

@MainActor
final class CallIdentityTests: XCTestCase {

    // MARK: - JSON-хелперы

    private func userJSON(id: String,
                          username: String,
                          name: String,
                          verified: Bool = false,
                          avatar: String? = nil) -> String {
        let avatarValue = avatar.map { "\"\($0)\"" } ?? "null"
        return """
        {"id":"\(id)","username":"\(username)","display_name":"\(name)","bio":null,
         "avatar_url":\(avatarValue),"official":false,"verified":\(verified),
         "blocked":false,"created_at":null}
        """
    }

    private func makeUser(id: String,
                          username: String,
                          name: String,
                          verified: Bool = false,
                          avatar: String? = nil) throws -> APIUser {
        try JSONDecoder().decode(APIUser.self,
                                 from: Data(userJSON(id: id, username: username, name: name,
                                                     verified: verified, avatar: avatar).utf8))
    }

    /// APICall с профилем другого участника. `peer == nil` — сервер не прислал
    /// профиль (например, VoIP-push/старое событие).
    private func callJSON(id: String,
                          initiator: String,
                          peer: String? = nil,
                          kind: String = "audio",
                          status: String = "ringing",
                          endReason: String? = nil) -> String {
        let peerValue = peer.map { "\"peer\":\($0)," } ?? ""
        let reason = endReason.map { "\"\($0)\"" } ?? "null"
        return """
        {"call_id":"\(id)","chat_id":"chat-1","initiator_id":"\(initiator)",
         "kind":"\(kind)","status":"\(status)",\(peerValue)
         "started_at":"2026-12-13T12:00:00Z","answered_at":null,"ended_at":null,
         "end_reason":\(reason),"ring_expires_at":"2099-01-01T00:00:00Z"}
        """
    }

    private func decodeCall(_ json: String) throws -> APICall {
        try JSONDecoder().decode(APICall.self, from: Data(json.utf8))
    }

    private func viewer(id: String, name: String, username: String) -> NXCallIdentityViewer {
        NXCallIdentityViewer(id: id, name: name, username: username)
    }

    /// Свежий gate без живого сервиса: сеть/CallKit не нужны.
    private func makeGate(viewer: APIUser) -> NXCallIdentityGate {
        let gate = NXCallIdentityGate.shared
        gate.reset()
        gate.configure(api: nil, me: viewer, service: nil)
        return gate
    }

    // MARK: - Контракт viewer-relative peer

    /// Входящий: сервер уже прислал инициатора (а не самого зрителя) — это
    /// единственный профиль, который можно показывать.
    func testIncomingPeerIsInitiatorRelativeToViewer() throws {
        let alice = userJSON(id: "u-alice", username: "alice", name: "Алиса",
                             verified: true, avatar: "/m/alice")
        let call = try decodeCall(callJSON(id: "call-1", initiator: "u-alice", peer: alice))
        let result = call.viewerRelativePeer(viewerID: "u-bob")
        XCTAssertEqual(result.peer?.id, "u-alice")
        XCTAssertEqual(result.peer?.displayName, "Алиса")
        XCTAssertEqual(result.peer?.verified, true)
        XCTAssertNil(result.issue, "корректный профиль не должен помечаться ошибкой")
    }

    /// Главный дефект: принимающий получил в peer собственный профиль.
    /// Это никогда не «звонящий» — только нейтральная подпись.
    func testSelfPeerOnIncomingIsRejected() throws {
        let bob = userJSON(id: "u-bob", username: "bob", name: "Боб")
        let call = try decodeCall(callJSON(id: "call-2", initiator: "u-alice", peer: bob))
        let result = call.viewerRelativePeer(viewerID: "u-bob")
        XCTAssertNil(result.peer, "свой профиль нельзя показывать как звонящего")
        XCTAssertEqual(result.issue, .peerIsViewer)
    }

    /// Входящий peer, который не является инициатором, — тоже противоречие:
    /// подставлять третьего человека в звонящего нельзя.
    func testIncomingPeerThatIsNotInitiatorIsRejected() throws {
        let carol = userJSON(id: "u-carol", username: "carol", name: "Кэрол")
        let call = try decodeCall(callJSON(id: "call-3", initiator: "u-alice", peer: carol))
        let result = call.viewerRelativePeer(viewerID: "u-bob")
        XCTAssertNil(result.peer)
        XCTAssertEqual(result.issue, .peerNotInitiator)
    }

    /// Без профиля и без зрителя доказать личность нельзя — нейтрально.
    func testMissingPeerAndUnknownViewerAreNeutral() throws {
        let withoutPeer = try decodeCall(callJSON(id: "call-4", initiator: "u-alice"))
        XCTAssertNil(withoutPeer.viewerRelativePeer(viewerID: "u-bob").peer)
        XCTAssertEqual(withoutPeer.viewerRelativePeer(viewerID: "u-bob").issue, .missingPeer)
        XCTAssertEqual(withoutPeer.viewerRelativePeer(viewerID: nil).issue, .noViewer)
        let blank = try decodeCall(callJSON(id: "call-5", initiator: "u-alice",
                                            peer: userJSON(id: "", username: "x", name: "X")))
        XCTAssertEqual(blank.viewerRelativePeer(viewerID: "u-bob").issue, .emptyPeerID)
    }

    /// Исходящий: инициатор — зритель, peer — вызываемый. Он не должен быть
    /// зрителем, иначе UI показал бы «звоню себе».
    func testOutgoingPeerIsCalleeAndNeverViewer() throws {
        let alice = userJSON(id: "u-alice", username: "alice", name: "Алиса")
        let bob = userJSON(id: "u-bob", username: "bob", name: "Боб")
        let outgoing = try decodeCall(callJSON(id: "call-6", initiator: "u-bob", peer: alice))
        let resolved = outgoing.viewerRelativePeer(viewerID: "u-bob")
        XCTAssertEqual(resolved.peer?.id, "u-alice")
        XCTAssertNil(resolved.issue)
        let broken = try decodeCall(callJSON(id: "call-7", initiator: "u-bob", peer: bob))
        XCTAssertEqual(broken.viewerRelativePeer(viewerID: "u-bob").issue, .peerIsViewer)
        XCTAssertTrue(outgoing.isIncomingCall(for: "u-bob") == false)
        XCTAssertTrue(outgoing.isIncomingCall(for: "u-alice") == true)
    }

    // MARK: - Политика подписей

    /// Сравнение личности: по id, и только при его отсутствии — по username.
    func testPolicyNeverTreatsViewerAsCaller() {
        let bob = viewer(id: "u-bob", name: "Боб", username: "bob")
        XCTAssertTrue(NXCallIdentityPolicy.isSelf(
            peer: NXCallPeer(userID: "u-bob", name: "Кто-то"), viewer: bob))
        XCTAssertTrue(NXCallIdentityPolicy.isSelf(
            peer: NXCallPeer(name: "Боб", username: "bob"), viewer: bob))
        XCTAssertFalse(NXCallIdentityPolicy.isSelf(
            peer: NXCallPeer(userID: "u-alice", name: "Алиса", username: "alice"), viewer: bob))
        XCTAssertTrue(NXCallIdentityPolicy.isSelfName("Боб", viewer: bob))
        XCTAssertTrue(NXCallIdentityPolicy.isSelfName("@bob", viewer: bob))
        XCTAssertFalse(NXCallIdentityPolicy.isSelfName("Алиса", viewer: bob))
    }

    /// CallKit: метка входящего — инициатор; self-имя и пустое имя — «NEXUS».
    /// remoteHandle — стабильный username, а не подпись, которая меняется.
    func testCallKitLabelsUseInitiatorAndNeutralFallback() {
        let bob = viewer(id: "u-bob", name: "Боб", username: "bob")
        let alice = NXCallPeer(userID: "u-alice", name: "Алиса", username: "alice")
        XCTAssertEqual(NXCallIdentityPolicy.incomingLabel(resolved: alice,
                                                          proposed: "Алиса",
                                                          viewer: bob), "Алиса")
        XCTAssertEqual(NXCallIdentityPolicy.incomingHandle(resolved: alice,
                                                           proposed: "Алиса",
                                                           viewer: bob), "alice")
        XCTAssertEqual(NXCallIdentityPolicy.incomingLabel(resolved: nil,
                                                          proposed: "Боб",
                                                          viewer: bob), "NEXUS")
        XCTAssertEqual(NXCallIdentityPolicy.incomingLabel(resolved: nil,
                                                          proposed: "  ",
                                                          viewer: bob), "NEXUS")
        XCTAssertEqual(NXCallIdentityPolicy.incomingLabel(resolved: nil,
                                                          proposed: "Собеседник",
                                                          viewer: bob), "NEXUS",
                       "служебная заглушка — не личность звонящего")
        XCTAssertEqual(NXCallIdentityPolicy.outgoingLabel(resolved: nil,
                                                          proposed: "Боб",
                                                          viewer: bob), "NEXUS")
        XCTAssertEqual(NXCallIdentityPolicy.outgoingLabel(resolved: alice,
                                                          proposed: "Алиса",
                                                          viewer: bob), "Алиса")
    }

    // MARK: - Gate: нейтральный fallback и обновление профиля

    /// Приглашение с собственным профилем в peer: имя не попадает ни в UI,
    /// ни в CallKit. Автообновление остаётся нейтральным.
    func testGateKeepsNeutralWhenInviteCarriesViewerAsPeer() throws {
        let bob = try makeUser(id: "u-bob", username: "bob", name: "Боб")
        let bobPeer = userJSON(id: "u-bob", username: "bob", name: "Боб")
        let gate = makeGate(viewer: bob)
        defer { gate.reset() }

        let call = try decodeCall(callJSON(id: "call-self", initiator: "u-alice", peer: bobPeer))
        gate.noteRealtimeEvent(type: "call.invite", call: call, fallbackChat: nil)

        XCTAssertNil(gate.resolvedPeers["call-self"])
        XCTAssertTrue(gate.neutralCallIDs.contains("call-self"))
        XCTAssertEqual(gate.lastIssue, .peerIsViewer)

        let selfPeer = NXCallPeer(userID: "u-bob", name: "Боб", username: "bob")
        let displayed = gate.peerForDisplay(selfPeer, callID: "call-self", isCaller: false)
        XCTAssertFalse(displayed.isKnownName, "нейтральная подпись вместо собственного профиля")
        XCTAssertEqual(gate.callKitIncomingLabel(proposed: "Боб", callID: "call-self"), "NEXUS")
        XCTAssertEqual(gate.callKitIncomingHandle(proposed: "Боб", callID: "call-self"), "NEXUS")
        XCTAssertNil(gate.callKitUpdatedLabel(proposed: "Боб", callID: "call-self"))
    }

    /// Корректное событие сразу даёт инициатора, а accept/end с испорченным
    /// peer не меняют звонящего на середине звонка.
    func testInitiatorSurvivesAcceptAndEndEvents() throws {
        let bob = try makeUser(id: "u-bob", username: "bob", name: "Боб")
        let alicePeer = userJSON(id: "u-alice", username: "alice", name: "Алиса",
                                 verified: true, avatar: "/m/alice")
        let bobPeer = userJSON(id: "u-bob", username: "bob", name: "Боб")
        let gate = makeGate(viewer: bob)
        defer { gate.reset() }

        let invite = try decodeCall(callJSON(id: "call-live", initiator: "u-alice",
                                             peer: alicePeer))
        gate.noteRealtimeEvent(type: "call.invite", call: invite, fallbackChat: nil)
        XCTAssertEqual(gate.resolvedPeers["call-live"]?.userID, "u-alice")

        // Регрессия контракта на поздних событиях: peer == зритель.
        let accept = try decodeCall(callJSON(id: "call-live", initiator: "u-alice",
                                             peer: bobPeer, status: "active"))
        gate.noteRealtimeEvent(type: "call.accept", call: accept, fallbackChat: nil)
        let end = try decodeCall(callJSON(id: "call-live", initiator: "u-alice",
                                          peer: bobPeer, status: "ended", endReason: "hangup"))
        gate.noteRealtimeEvent(type: "call.end", call: end, fallbackChat: nil)

        XCTAssertEqual(gate.resolvedPeers["call-live"]?.userID, "u-alice",
                       "инициатор обязан пережить accept/end")
        let selfPeer = NXCallPeer(userID: "u-bob", name: "Боб", username: "bob")
        let displayed = gate.peerForDisplay(selfPeer, callID: "call-live", isCaller: false)
        XCTAssertEqual(displayed.userID, "u-alice")
        XCTAssertEqual(gate.callKitUpdatedLabel(proposed: "Боб", callID: "call-live"), "Алиса")
    }

    /// Исходящий: на экране вызываемый, а неизвестный/собственный профиль —
    /// нейтральная подпись «Звонок», а не имя зрителя.
    func testOutgoingDisplayNeverFallsBackToViewer() throws {
        let bob = try makeUser(id: "u-bob", username: "bob", name: "Боб")
        let gate = makeGate(viewer: bob)
        defer { gate.reset() }

        let selfPeer = NXCallPeer(userID: "u-bob", name: "Боб", username: "bob")
        XCTAssertFalse(gate.peerForDisplay(selfPeer, callID: "call-out",
                                           isCaller: true).isKnownName)
        XCTAssertFalse(gate.peerForDisplay(nil, callID: "call-out",
                                           isCaller: true).isKnownName)
        let callee = NXCallPeer(userID: "u-alice", name: "Алиса", username: "alice")
        XCTAssertEqual(gate.peerForDisplay(callee, callID: "call-out",
                                           isCaller: true).userID, "u-alice")
    }

    /// Профиль из REST: имя, аватар и галочка появляются после подтверждения,
    /// а не подставляются до него.
    func testGateUpdatesProfileFromREST() async throws {
        let bob = try makeUser(id: "u-bob", username: "bob", name: "Боб")
        let alice = try makeUser(id: "u-alice", username: "alice", name: "Алиса",
                                 verified: true, avatar: "/m/alice")
        let gate = makeGate(viewer: bob)
        defer { gate.reset() }

        let selfPeer = NXCallPeer(userID: "u-bob", name: "Боб", username: "bob")
        XCTAssertFalse(gate.peerForDisplay(selfPeer, callID: "call-rest", isCaller: false).isKnownName,
                       "до REST звонящий неизвестен — только нейтральная подпись")

        let call = try decodeCall(callJSON(id: "call-rest", initiator: "u-alice",
                                           peer: userJSON(id: "u-alice", username: "alice",
                                                          name: "Алиса", verified: true,
                                                          avatar: "/m/alice")))
        gate.installProfileFetcher { callID in
            XCTAssertEqual(callID, "call-rest")
            return call
        }
        let resolution = await gate.resolveNow(callID: "call-rest")
        guard case .resolved(let peer) = resolution else {
            XCTFail("корректный профиль обязан примениться")
            return
        }
        XCTAssertEqual(peer.userID, "u-alice")
        XCTAssertEqual(peer.avatarURL, "/m/alice")
        XCTAssertEqual(peer.verified, true)
        XCTAssertEqual(gate.resolvedPeers["call-rest"]?.displayName, "Алиса")

        // In-app: даже если session.peer остался профилем зрителя, экран
        // показывает подтверждённого инициатора.
        XCTAssertEqual(gate.peerForDisplay(selfPeer, callID: "call-rest",
                                           isCaller: false).userID, "u-alice")
        // CallKit: localizedCallerName обновляется после REST.
        XCTAssertEqual(gate.callKitIncomingLabel(proposed: "Боб", callID: "call-rest"), "Алиса")
        XCTAssertEqual(gate.callKitUpdatedLabel(proposed: "Боб", callID: "call-rest"), "Алиса")
        XCTAssertTrue(gate.neutralCallIDs.contains("call-rest") == false)
    }

    /// REST ответил тем же self-профилем: gate не верит ему и оставляет
    /// нейтральную подпись (сервер ещё не исправлен/не догнал).
    func testGateRejectsSelfProfileFromREST() async throws {
        let bob = try makeUser(id: "u-bob", username: "bob", name: "Боб")
        let gate = makeGate(viewer: bob)
        defer { gate.reset() }

        let call = try decodeCall(callJSON(id: "call-bad", initiator: "u-alice",
                                           peer: userJSON(id: "u-bob", username: "bob",
                                                          name: "Боб")))
        gate.installProfileFetcher { _ in call }
        let resolution = await gate.resolveNow(callID: "call-bad")
        guard case .rejected(let issue) = resolution else {
            XCTFail("self-профиль обязан быть отвергнут")
            return
        }
        XCTAssertEqual(issue, .peerIsViewer)
        XCTAssertNil(gate.resolvedPeers["call-bad"])
        XCTAssertTrue(gate.neutralCallIDs.contains("call-bad"))
        XCTAssertEqual(gate.callKitIncomingLabel(proposed: "Боб", callID: "call-bad"), "NEXUS")
    }

    /// Сквозная проверка через настоящий state machine: gate получает событие
    /// до сервиса (как NexusApp), а CallKit-метка читается уже после того, как
    /// сервис создал session. Транзиентная фаза idle при создании session не
    /// имеет права потерять проверенного инициатора и «третье лицо» не станет
    /// звонящим.
    func testCallKitLabelSurvivesSessionCreationAndRejectsThirdPartyPeer() async throws {
        final class NoopTransport: NXCallTransport {
            func createCall(chatId: String, kind: APICallKind,
                            clientCallId: String) async throws -> APICall {
                throw APIError(code: "not_used", detail: nil)
            }
            func fetchCall(id: String) async throws -> APICall {
                throw APIError(code: "not_used", detail: nil)
            }
            func acceptCall(id: String) async throws -> APICall {
                throw APIError(code: "not_used", detail: nil)
            }
            func rejectCall(id: String, reason: String?) async throws -> APICall {
                throw APIError(code: "not_used", detail: nil)
            }
            func cancelCall(id: String) async throws -> APICall {
                throw APIError(code: "not_used", detail: nil)
            }
            func endCall(id: String) async throws -> APICall {
                throw APIError(code: "not_used", detail: nil)
            }
            func callHistory(before: String?, limit: Int) async throws -> APICallHistoryPage {
                throw APIError(code: "not_used", detail: nil)
            }
            func createDirectChat(peerId: String) async throws -> APIChat {
                throw APIError(code: "not_used", detail: nil)
            }
        }

        let bob = try makeUser(id: "u-bob", username: "bob", name: "Боб")
        let alicePeer = userJSON(id: "u-alice", username: "alice", name: "Алиса")
        let carolPeer = userJSON(id: "u-carol", username: "carol", name: "Кэрол")
        let gate = makeGate(viewer: bob)
        let service = NXCallService(transport: NoopTransport(), platform: .unavailable)
        gate.configure(api: nil, me: bob, service: service)
        defer {
            gate.reset()
        }

        // «Третье лицо» в peer вместо инициатора: нейтрально.
        let badInvite = try decodeCall(callJSON(id: "call-third", initiator: "u-alice",
                                                peer: carolPeer))
        gate.noteRealtimeEvent(type: "call.invite", call: badInvite, fallbackChat: nil)
        service.handleRealtimeEvent(type: "call.invite", call: badInvite, fallbackChat: nil)
        XCTAssertEqual(service.session?.callID, "call-third")
        XCTAssertEqual(service.phase, .incoming)
        XCTAssertEqual(gate.callKitIncomingLabel(proposed: "Кэрол", callID: "call-third"),
                       "NEXUS", "третье лицо не может стать звонящим")
        XCTAssertEqual(gate.callKitIncomingHandle(proposed: "Кэрол", callID: "call-third"),
                       "NEXUS")
        await service.detach()

        // Корректный инициатор: CallKit получает инициатора, а не зрителя.
        let goodInvite = try decodeCall(callJSON(id: "call-good", initiator: "u-alice",
                                                 peer: alicePeer))
        gate.noteRealtimeEvent(type: "call.invite", call: goodInvite, fallbackChat: nil)
        service.handleRealtimeEvent(type: "call.invite", call: goodInvite, fallbackChat: nil)
        XCTAssertEqual(gate.callKitIncomingLabel(proposed: "Алиса", callID: "call-good"), "Алиса")
        XCTAssertEqual(gate.callKitIncomingHandle(proposed: "Алиса", callID: "call-good"), "alice")
        await service.detach()
    }

    /// VoIP-push: opaque ids, личность не выдумывается; до входа профиль не
    /// запрашивается и остаётся нейтральная подпись.
    func testVoicePushIsOpaqueAndStaysNeutralBeforeSignIn() throws {
        let gate = NXCallIdentityGate.shared
        gate.reset()
        gate.noteVoIPPush(callID: "call-push")
        XCTAssertNil(gate.resolvedPeers["call-push"])
        let displayed = gate.peerForDisplay(NXCallPeer(name: ""),
                                            callID: "call-push", isCaller: false)
        XCTAssertFalse(displayed.isKnownName)

        let bob = try makeUser(id: "u-bob", username: "bob", name: "Боб")
        gate.configure(api: nil, me: bob, service: nil)
        XCTAssertNil(gate.resolvedPeers["call-push"],
                     "без REST имя не появляется — выдумывать его нельзя")
        XCTAssertEqual(gate.callKitIncomingLabel(proposed: "NEXUS", callID: "call-push"), "NEXUS")
        gate.reset()
    }

    // MARK: - Прочитанность

    /// Цель прочитанности — обработанные сообщения; серверный last_seq
    /// допустим только когда истории на устройстве ещё нет, а неразобранный
    /// MLS-элемент ограничивает рубеж, чтобы не «прочитать» невидимое.
    func testReadReceiptTargetUsesProcessedMessagesFirst() {
        XCTAssertEqual(NXReadReceiptPolicy.target(processedMaxSeq: 42, chatLastSeq: 100,
                                                  unresolvedMinSeq: nil), 42)
        XCTAssertEqual(NXReadReceiptPolicy.target(processedMaxSeq: 0, chatLastSeq: 100,
                                                  unresolvedMinSeq: nil), 100)
        XCTAssertNil(NXReadReceiptPolicy.target(processedMaxSeq: 0, chatLastSeq: 0,
                                                unresolvedMinSeq: nil))
        // Барьер: шаг за нерасшифрованное сообщение запрещён.
        XCTAssertEqual(NXReadReceiptPolicy.target(processedMaxSeq: 42, chatLastSeq: 100,
                                                  unresolvedMinSeq: 30), 29)
        XCTAssertEqual(NXReadReceiptPolicy.target(processedMaxSeq: 42, chatLastSeq: 100,
                                                  unresolvedMinSeq: 43), 42)
        XCTAssertNil(NXReadReceiptPolicy.target(processedMaxSeq: 0, chatLastSeq: 100,
                                                unresolvedMinSeq: 1))
        // Барьер, который сервер уже перешагнул, не блокирует новые
        // прочитанные сообщения (маркер назад не двигаем).
        XCTAssertEqual(NXReadReceiptPolicy.target(processedMaxSeq: 42, chatLastSeq: 100,
                                                  unresolvedMinSeq: 30,
                                                  serverConfirmed: 30), 42)
        XCTAssertEqual(NXReadReceiptPolicy.target(processedMaxSeq: 42, chatLastSeq: 100,
                                                  unresolvedMinSeq: 30,
                                                  serverConfirmed: 29), 29)
    }

    /// Локальный маркер не участвует в решении: повторная отправка возможна
    /// всегда, пока сервер не подтвердил seq в этой сессии. Счётчик
    /// непрочитанных гаснет только после полного подтверждения.
    func testReadReceiptSendsUntilServerConfirmsAndClearsUnread() {
        XCTAssertTrue(NXReadReceiptPolicy.shouldSend(target: 42, serverConfirmed: 0))
        XCTAssertTrue(NXReadReceiptPolicy.shouldSend(target: 42, serverConfirmed: 41))
        XCTAssertFalse(NXReadReceiptPolicy.shouldSend(target: 42, serverConfirmed: 42))
        XCTAssertFalse(NXReadReceiptPolicy.shouldSend(target: 42, serverConfirmed: 50))

        XCTAssertFalse(NXReadReceiptPolicy.clearsUnread(serverLastRead: 41, target: 42))
        XCTAssertTrue(NXReadReceiptPolicy.clearsUnread(serverLastRead: 42, target: 42))
        XCTAssertTrue(NXReadReceiptPolicy.clearsUnread(serverLastRead: 99, target: 42))

        // «Непрочитанные» гаснут только когда сервер подтвердил весь показанный
        // диапазон: read receipt, упёршийся в неразобранный MLS-барьер, не
        // имеет права выглядеть как «прочитано всё».
        XCTAssertTrue(NXReadReceiptPolicy.unreadCanClear(serverLastRead: 42, target: 42,
                                                         processedMaxSeq: 42))
        XCTAssertTrue(NXReadReceiptPolicy.unreadCanClear(serverLastRead: 99, target: 42,
                                                         processedMaxSeq: 42))
        XCTAssertFalse(NXReadReceiptPolicy.unreadCanClear(serverLastRead: 41, target: 42,
                                                          processedMaxSeq: 42))
        XCTAssertFalse(NXReadReceiptPolicy.unreadCanClear(serverLastRead: 30, target: 30,
                                                          processedMaxSeq: 42),
                       "барьер не должен гасить счётчик")
        // Явное действие из списка без загруженной истории: серверный маркер —
        // вся правда.
        XCTAssertTrue(NXReadReceiptPolicy.unreadCanClear(serverLastRead: 30, target: 30,
                                                         processedMaxSeq: 0))
    }

    // MARK: - VoIP payload

    /// Parser push: только ids/вид; «пропущенный» и мусор не рисуют входящий
    /// звонок, а поля личности игнорируются (фиксируем только их имена).
    func testVoIPPushPayloadParsingNeverUsesIdentityFields() {
        let parsed = NXVoIPPushPayload.parse(["call_id": " call-1 ",
                                              "kind": "CALL",
                                              "chat_id": " chat-1 "])
        XCTAssertEqual(parsed?.callID, "call-1")
        XCTAssertEqual(parsed?.kind, "call")
        XCTAssertEqual(parsed?.chatID, "chat-1")
        XCTAssertEqual(parsed?.invitesAnswer, true)

        XCTAssertNil(NXVoIPPushPayload.parse(["kind": "call"]))
        XCTAssertNil(NXVoIPPushPayload.parse(["call_id": "   "]))
        XCTAssertEqual(NXVoIPPushPayload.parse(["call_id": "c-2", "kind": "missed"])?
            .invitesAnswer, false)

        let fields = NXVoIPPushPayload.identityFieldsPresent(in: ["call_id": "c-3",
                                                                  "caller_name": "Алиса",
                                                                  "peer_name": "Алиса",
                                                                  "display_name": "Алиса",
                                                                  "unrelated": "x"])
        XCTAssertEqual(Set(fields), Set(["caller_name", "peer_name", "display_name"]),
                       "личность из пуша не читается, фиксируются только имена полей")
        let emptyChat = NXVoIPPushPayload.parse(["call_id": "c-4", "chat_id": ""])
        XCTAssertNil(emptyChat?.chatID)
    }
}
