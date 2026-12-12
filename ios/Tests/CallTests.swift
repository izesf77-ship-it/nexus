//
//  CallTests.swift
//  NEXUSTests
//
//  Тесты клиентской части звонков: декодирование серверного контракта и
//  машина состояний. Живого backend/LiveKit здесь нет и быть не может,
//  поэтому проверяется ровно то, что обещает клиент: без подтверждения
//  сервера и без медиаканала «успешного» звонка не появляется, а причина
//  показывается настоящая.
//

import Foundation
import SwiftUI
import XCTest
@testable import Nexus

@MainActor
final class CallTests: XCTestCase {

    // MARK: - Хелперы

    private func decodeCall(_ json: String) throws -> APICall {
        try JSONDecoder().decode(APICall.self, from: Data(json.utf8))
    }

    private func callJSON(id: String,
                          chatID: String = "chat-1",
                          kind: String = "audio",
                          status: String = "ringing",
                          initiator: String = "u2",
                          withLiveKit: Bool = false,
                          endReason: String? = nil,
                          extra: String = "") -> String {
        let reason = endReason.map { "\"\($0)\"" } ?? "null"
        let livekit = withLiveKit
            ? #", "livekit":{"url":"wss:\/\/sfu.example\/livekit","token":"token-device","room":"\#(id)","identity":"device-1","expires_at":"2026-12-12T12:10:00Z"}"#
            : ""
        return """
        {"call_id":"\(id)","chat_id":"\(chatID)","initiator_id":"\(initiator)",
         "kind":"\(kind)","status":"\(status)","started_at":"2026-12-12T12:00:00Z",
         "answered_at":null,"ended_at":null,"end_reason":\(reason),
         "ring_expires_at":"2099-01-01T00:00:00Z","peer":null\(livekit)\(extra)}
        """
    }

    private func makeChat(id: String = "chat-1") throws -> APIChat {
        let json = """
        {"id":"\(id)","type":"direct","title":null,
         "peer":{"id":"u2","username":"boris","display_name":"Борис","avatar_url":null,"verified":true},
         "unread_count":0,"last_seq":0,"last_message":null,"created_at":null}
        """
        return try JSONDecoder().decode(APIChat.self, from: Data(json.utf8))
    }

    private func waitUntil(_ timeout: TimeInterval = 3,
                           file: StaticString = #filePath,
                           line: UInt = #line,
                           _ condition: @escaping @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("условие не наступило за \(timeout) с", file: file, line: line)
    }

    // MARK: - Транспорт-заглушка

    private final class MockCallTransport: NXCallTransport {
        var createResult: Result<APICall, Error> = .failure(APIError(code: "http_404", detail: nil))
        var fetchResult: Result<APICall, Error> = .failure(APIError(code: "http_404", detail: nil))
        var acceptResult: Result<APICall, Error> = .failure(APIError(code: "http_404", detail: nil))
        var rejectResult: Result<APICall, Error> = .failure(APIError(code: "http_404", detail: nil))
        var cancelResult: Result<APICall, Error> = .failure(APIError(code: "http_404", detail: nil))
        var endResult: Result<APICall, Error> = .failure(APIError(code: "http_404", detail: nil))
        var historyResult: Result<APICallHistoryPage, Error> = .failure(APIError(code: "http_404", detail: nil))
        var directChatResult: Result<APIChat, Error> = .failure(APIError(code: "http_404", detail: nil))

        private(set) var createdChatIDs: [String] = []
        private(set) var clientCallIDs: [String] = []
        private(set) var acceptedIDs: [String] = []
        private(set) var rejectedIDs: [String] = []
        private(set) var cancelledIDs: [String] = []
        private(set) var endedIDs: [String] = []

        func createCall(chatId: String, kind: APICallKind, clientCallId: String) async throws -> APICall {
            createdChatIDs.append(chatId)
            clientCallIDs.append(clientCallId)
            return try createResult.get()
        }

        func fetchCall(id: String) async throws -> APICall {
            try fetchResult.get()
        }

        func acceptCall(id: String) async throws -> APICall {
            acceptedIDs.append(id)
            return try acceptResult.get()
        }

        func rejectCall(id: String, reason: String?) async throws -> APICall {
            rejectedIDs.append(id)
            return try rejectResult.get()
        }

        func cancelCall(id: String) async throws -> APICall {
            cancelledIDs.append(id)
            return try cancelResult.get()
        }

        func endCall(id: String) async throws -> APICall {
            endedIDs.append(id)
            return try endResult.get()
        }

        func callHistory(before: String?, limit: Int) async throws -> APICallHistoryPage {
            try historyResult.get()
        }

        func createDirectChat(peerId: String) async throws -> APIChat {
            try directChatResult.get()
        }
    }

    private func makeService(_ transport: MockCallTransport) -> NXCallService {
        NXCallService(transport: transport,
                      mediaFactory: { NXUnavailableLiveKitClient() })
    }

    // MARK: - Медиа-клиент-запись

    /// Медиа-клиент, который ничего не изображает, но записывает, с каким
    /// ключом его попросили подключиться: так проверяется проводка E2EE без
    /// живого LiveKit и без сети.
    @MainActor
    private final class RecordingMediaClient: NXLiveKitCallClient {
        var onStateChange: (@MainActor (NXCallMediaState) -> Void)?
        var onRemoteVideoChanged: (@MainActor () -> Void)?
        var onLocalVideoChanged: (@MainActor () -> Void)?
        var onE2EEStateChange: (@MainActor (Bool) -> Void)?
        var isE2EEActive = false

        private(set) var connectedURL: URL?
        private(set) var receivedE2EEKey: Data?
        private(set) var disconnectCount = 0

        func connect(url: URL, token: String, videoEnabled: Bool, e2eeKey: Data?) async throws {
            connectedURL = url
            receivedE2EEKey = e2eeKey
            onStateChange?(.connected)
        }

        func disconnect() async { disconnectCount += 1 }
        func setMicrophone(enabled: Bool) async throws {}
        func setCamera(enabled: Bool) async throws {}
        func flipCamera() async throws {}
        func setSpeaker(enabled: Bool) async throws {}
        func remoteVideoView() -> AnyView? { nil }
        func localVideoView() -> AnyView? { nil }
        var hasRemoteVideo: Bool { false }
        var hasLocalVideo: Bool { false }

        /// Эмулирует подтверждение E2EE самим SDK (E2EEState.ok).
        func confirmE2EE() {
            isE2EEActive = true
            onE2EEStateChange?(true)
        }
    }

    // MARK: - Контракт сервера

    func testAPICallDecodesRESTShape() throws {
        let call = try decodeCall(callJSON(id: "call-1", kind: "video", withLiveKit: true))
        XCTAssertEqual(call.id, "call-1")
        XCTAssertEqual(call.chatId, "chat-1")
        XCTAssertEqual(call.initiatorId, "u2")
        XCTAssertEqual(call.kind, .video)
        XCTAssertEqual(call.status, "ringing")
        XCTAssertTrue(call.isRinging)
        XCTAssertFalse(call.isTerminal)
        XCTAssertEqual(call.ringExpiresAt, "2099-01-01T00:00:00Z")
        XCTAssertEqual(call.livekit?.url, "wss://sfu.example/livekit")
        XCTAssertEqual(call.livekit?.token, "token-device")
        XCTAssertTrue(call.livekit?.isUsable == true)
        XCTAssertNil(call.actorId)
    }

    func testAPICallDecodesWebSocketVariants() throws {
        // WS-пейлоад дублирует status как state и добавляет actor_id; токена
        // в нём нет намеренно (outbox долговечный).
        let json = """
        {"call_id":"call-2","chat_id":"chat-9","initiator_id":"u2","kind":"audio",
         "state":"ended","end_reason":"timeout","actor_id":"","started_at":"2026-12-12T12:00:00Z"}
        """
        let call = try decodeCall(json)
        XCTAssertEqual(call.id, "call-2")
        XCTAssertEqual(call.status, "ended")
        XCTAssertTrue(call.isTerminal)
        XCTAssertEqual(call.endReason, "timeout")
        XCTAssertEqual(call.actorId, "")
        XCTAssertNil(call.livekit)
        XCTAssertEqual(call.kind, .audio)
    }

    func testAPICallWithoutIDIsRejected() {
        let json = #"{"chat_id":"chat-1","status":"ringing"}"#
        XCTAssertThrowsError(try decodeCall(json)) { error in
            XCTAssertTrue(error is DecodingError)
        }
    }

    func testCallHistoryDecodes() throws {
        let json = """
        {"calls":[\(callJSON(id: "call-3")),\(callJSON(id: "call-4", status: "ended"))],
         "has_more":true}
        """
        let page = try JSONDecoder().decode(APICallHistoryPage.self, from: Data(json.utf8))
        XCTAssertEqual(page.calls.count, 2)
        XCTAssertEqual(page.calls.first?.id, "call-3")
        XCTAssertTrue(page.hasMore)
    }

    func testServiceLoadsCallHistory() async throws {
        let transport = MockCallTransport()
        let json = """
        {"calls":[\(callJSON(id: "call-20", status: "ended", endReason: "hangup"))],
         "has_more":false}
        """
        transport.historyResult = .success(
            try JSONDecoder().decode(APICallHistoryPage.self, from: Data(json.utf8)))
        let service = makeService(transport)

        let calls = await service.loadHistory(before: nil, limit: 20)
        XCTAssertEqual(calls.map(\.id), ["call-20"])
        XCTAssertEqual(service.history.map(\.id), ["call-20"])
        XCTAssertEqual(calls.first?.endReason, "hangup")
    }

    // MARK: - Медиа

    func testUnavailableLiveKitClientThrowsRealReason() async {
        let client = NXUnavailableLiveKitClient()
        XCTAssertFalse(client.hasRemoteVideo)
        do {
            try await client.connect(url: URL(string: "wss://sfu.example")!,
                                     token: "x",
                                     videoEnabled: true,
                                     e2eeKey: nil)
            XCTFail("connect без LiveKit не должен проходить успешно")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("LiveKit Swift SDK не подключён"),
                          "причина должна объяснять отсутствие SDK: \(error.localizedDescription)")
        }
    }

    // MARK: - LiveKit SDK и E2EE

    /// Пин SDK проверяется не только в ios/project.yml: если XcodeGen или
    /// резолв пакета молча потеряет LiveKit, canImport(LiveKit) выключится,
    /// фабрика вернёт заглушку — и звонки будут «тихо» падать без медиа.
    /// Этот тест падает первым.
    func testLiveKitSDKIsLinkedIntoTheIOSBuild() {
        XCTAssertTrue(NXLiveKitClientFactory.isLinked,
                      "LiveKit SDK не влинкован: canImport(LiveKit) == false, ios/project.yml не применился")
        XCTAssertEqual(NXLiveKitClientFactory.linkedSDKVersion, "2.21.0",
                       "обновите точный пин в ios/project.yml и константу в этом тесте вместе")
    }

    /// Ключ E2EE из слоя звонка доходит до медиа-клиента, но в состояние
    /// звонка (а значит и в UI) попадает только после E2EEState.ok от SDK.
    func testE2EEKeyIsPassedToMediaClientAndNotToUIState() async throws {
        let transport = MockCallTransport()
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: "call-e2ee", status: "active", withLiveKit: true)))
        let media = RecordingMediaClient()
        let key = Data((0..<32).map { UInt8($0) })
        let service = NXCallService(transport: transport,
                                    mediaFactory: { media },
                                    e2eeKeyProvider: { _ in key })

        service.handleRealtimeEvent(type: "call.invite",
                                    call: try decodeCall(callJSON(id: "call-e2ee")),
                                    fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)
        service.acceptIncoming()

        await waitUntil { media.connectedURL != nil }
        XCTAssertEqual(media.receivedE2EEKey, key,
                       "общий ключ обязан дойти до медиа-клиента")
        XCTAssertFalse(service.session?.isE2EE ?? true,
                       "до подтверждения SDK UI не должен показывать E2EE")

        media.confirmE2EE()
        await waitUntil { service.session?.isE2EE == true }
    }

    /// Без ключа (сервер звонков пока его не выдаёт) медиа-клиент получает
    /// nil: E2EE не включается, остаётся только DTLS-SRTP.
    func testNoE2EEKeyMeansPlainDTLSSRTP() async throws {
        let transport = MockCallTransport()
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: "call-plain", status: "active", withLiveKit: true)))
        let media = RecordingMediaClient()
        let service = NXCallService(transport: transport,
                                    mediaFactory: { media },
                                    e2eeKeyProvider: { _ in nil })

        service.handleRealtimeEvent(type: "call.invite",
                                    call: try decodeCall(callJSON(id: "call-plain")),
                                    fallbackChat: nil)
        service.acceptIncoming()

        await waitUntil { media.connectedURL != nil }
        XCTAssertNil(media.receivedE2EEKey)
        XCTAssertFalse(service.session?.isE2EE ?? true)
    }

    // MARK: - Машина состояний

    func testStartCallFailureShowsRealErrorAndAllowsRetry() async throws {
        let transport = MockCallTransport()
        transport.createResult = .failure(APIError(code: "busy", detail: nil))
        let service = makeService(transport)

        service.startCall(chat: try makeChat(), kind: .audio)
        XCTAssertEqual(service.phase, .outgoing)

        await waitUntil { service.phase == .failed }
        XCTAssertTrue(transport.createdChatIDs == ["chat-1"])
        XCTAssertNotNil(service.failure)
        XCTAssertTrue(service.failure?.message.contains("разговаривает") == true,
                      "409 busy должен читаться как занятость: \(service.failure?.message ?? "nil")")
        XCTAssertTrue(service.canRetry)
    }

    func testOutgoingCallFailsWhenMediaIsUnavailable() async throws {
        let transport = MockCallTransport()
        transport.createResult = .success(try decodeCall(callJSON(id: "call-10")))
        transport.fetchResult = .success(try decodeCall(
            callJSON(id: "call-10", status: "active", withLiveKit: true)))
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-10", status: "ended", endReason: "hangup")))
        let service = makeService(transport)

        service.startCall(chat: try makeChat(), kind: .video)
        await waitUntil { service.session?.callID == "call-10" }

        // Собеседник принял: WS-событие без токена, токен берётся REST-опросом.
        let accepted = try decodeCall(callJSON(id: "call-10", status: "active"))
        service.handleRealtimeEvent(type: "call.accept", call: accepted, fallbackChat: nil)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-10"] }
        XCTAssertEqual(transport.endedIDs, ["call-10"],
                       "без медиа звонок обязан завершиться и на сервере")
        XCTAssertTrue(service.failure?.message.contains("LiveKit") == true,
                      "причина должна называть реальный блокер: \(service.failure?.message ?? "nil")")
        XCTAssertFalse(service.canRetry, "без медиа повторять нечего")
    }

    func testIncomingRejectEndsCall() async throws {
        let transport = MockCallTransport()
        transport.rejectResult = .success(try decodeCall(
            callJSON(id: "call-11", status: "declined", endReason: "declined")))
        let service = makeService(transport)

        let invite = try decodeCall(callJSON(id: "call-11"))
        service.handleRealtimeEvent(type: "call.invite", call: invite, fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)

        service.rejectIncoming()
        await waitUntil { service.phase == .ended }
        XCTAssertEqual(transport.rejectedIDs, ["call-11"])
        XCTAssertEqual(service.session?.endReason, "declined")
        XCTAssertEqual(NXCallText.endTitle(service.session!), "Вы отклонили звонок")
    }

    func testIncomingAcceptWithoutMediaFailsAndEndsServerCall() async throws {
        let transport = MockCallTransport()
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: "call-12", status: "active", withLiveKit: true)))
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-12", status: "ended", endReason: "hangup")))
        let service = makeService(transport)

        let invite = try decodeCall(callJSON(id: "call-12"))
        service.handleRealtimeEvent(type: "call.invite", call: invite, fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)

        service.acceptIncoming()
        await waitUntil {
            service.phase == .failed && transport.endedIDs == ["call-12"]
        }
        XCTAssertEqual(service.phase, .failed,
                       "без LiveKit фаза active означала бы фальшивый успех")
        XCTAssertTrue(service.failure?.message.contains("LiveKit") == true)
    }

    func testRemoteCancelClosesIncomingCall() async throws {
        let transport = MockCallTransport()
        let service = makeService(transport)

        let invite = try decodeCall(callJSON(id: "call-13"))
        service.handleRealtimeEvent(type: "call.invite", call: invite, fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)

        let cancelled = try decodeCall(
            callJSON(id: "call-13", status: "ended", endReason: "canceled"))
        service.handleRealtimeEvent(type: "call.cancel", call: cancelled, fallbackChat: nil)
        XCTAssertEqual(service.phase, .ended)
        XCTAssertEqual(NXCallText.endTitle(service.session!), "Звонок отменён")
        XCTAssertTrue(transport.rejectedIDs.isEmpty,
                      "закрытие по событию сервера не требует лишнего REST-вызова")
    }

    // MARK: - Тексты

    func testErrorTextMapsContractCodes() {
        XCTAssertTrue(NXCallText.message(for: APIError(code: "busy", detail: nil))
            .contains("разговаривает"))
        XCTAssertTrue(NXCallText.message(for: APIError(code: "livekit_unavailable", detail: nil))
            .contains("LiveKit"))
        XCTAssertTrue(NXCallText.message(for: APIError(code: "calls_not_supported", detail: nil))
            .contains("группах"))
        XCTAssertTrue(NXCallText.message(for: APIError(code: "call_not_ringing", detail: nil))
            .contains("не звонит"))
        XCTAssertTrue(NXCallText.message(for: APIError(code: "http_404", detail: nil))
            .contains("/v1/calls"))
        XCTAssertTrue(NXCallText.message(for: URLError(.notConnectedToInternet))
            .contains("Нет интернета"))
    }

    func testDurationFormatting() {
        XCTAssertEqual(NXCallText.duration(0), "00:00")
        XCTAssertEqual(NXCallText.duration(65), "01:05")
        XCTAssertEqual(NXCallText.duration(3600), "1:00:00")
        XCTAssertEqual(NXCallText.duration(3661), "1:01:01")
    }
}
