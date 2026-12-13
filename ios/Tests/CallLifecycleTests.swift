//
//  CallLifecycleTests.swift
//  NEXUSTests
//
//  Р–РёР·РЅРµРЅРЅС‹Р№ С†РёРєР» РїРѕРґРєР»СЋС‡РµРЅРёСЏ РѕР±С‰РµРіРѕ СЃРµСЂРІРёСЃР° Р·РІРѕРЅРєР° Рє СЃРµСЃСЃРёРё:
//  attach/detach/re-attach, РїРѕРєРѕР»РµРЅРёРµ РїРѕРґРєР»СЋС‡РµРЅРёСЏ (generation token) Рё РіРѕРЅРєРё,
//  С‚РѕС‡РЅС‹Рµ РїСЂРёС‡РёРЅС‹ РѕС‚РєР°Р·Р° РґРѕ РїРѕРґРєР»СЋС‡РµРЅРёСЏ.
//
//  Root cause, РєРѕС‚РѕСЂС‹Р№ СЌС‚Рё С‚РµСЃС‚С‹ Р·Р°РєСЂС‹РІР°СЋС‚: РЅР° СЂРµР°Р»СЊРЅРѕРј iPhone startCall()
//  РІРёРґРµР» transport == nil Рё РїРѕРєР°Р·С‹РІР°Р» generic В«РЎРµСЃСЃРёСЏ РµС‰С‘ РЅРµ РіРѕС‚РѕРІР°. Р’РѕР№РґРёС‚Рµ
//  Р·Р°РЅРѕРІРѕВ» вЂ” С…РѕС‚СЏ С‡РµР»РѕРІРµРє РЅРёРєСѓРґР° РЅРµ РІС‹С…РѕРґРёР», РїСЂРѕСЃС‚Рѕ СЃРµСЂРІРёСЃ Р·РІРѕРЅРєР° РЅРµ Р±С‹Р»
//  РїРѕРґРєР»СЋС‡С‘РЅ Рє СЃРµСЃСЃРёРё РЅР° РѕРґРЅРѕРј РёР· РїСѓС‚РµР№ РІС…РѕРґР°/РІРѕСЃСЃС‚Р°РЅРѕРІР»РµРЅРёСЏ. Р—РґРµСЃСЊ
//  РїСЂРѕРІРµСЂСЏРµС‚СЃСЏ РєРѕРЅС‚СЂР°РєС‚:
//    * attach() вЂ” РµРґРёРЅСЃС‚РІРµРЅРЅР°СЏ С‚РѕС‡РєР° РїРѕРґРєР»СЋС‡РµРЅРёСЏ Рє СЃРµСЃСЃРёРё; РѕРЅ РёРґРµРјРїРѕС‚РµРЅС‚РµРЅ,
//      Р°РєС‚РёРІРЅС‹Р№ Р·РІРѕРЅРѕРє РЅРµ СЃР±СЂР°СЃС‹РІР°РµС‚ Рё РЅРµ РѕСЃС‚Р°РІР»СЏРµС‚ СЃС‚Р°СЂС‹Р№ С‚СЂР°РЅСЃРїРѕСЂС‚;
//    * РґРѕ attach() startCall() РѕС‚РєР°Р·С‹РІР°РµС‚ СЃСЂР°Р·Сѓ Рё С‚РѕС‡РЅРѕ (В«СЃРµСЂРІРёСЃ Р·РІРѕРЅРєРѕРІ РµС‰С‘
//      РЅРµ РїРѕРґРєР»СЋС‡С‘РЅВ», Р° РЅРµ В«РІРѕР№РґРёС‚Рµ Р·Р°РЅРѕРІРѕВ»), РЅРёС‡РµРіРѕ РЅРµ РЅР°С‡РёРЅР°СЏ (РЅРё СЃРµСЃСЃРёРё,
//      РЅРё РјРµРґРёР°, РЅРё Р°СѓРґРёРѕСЃРµСЃСЃРёРё);
//    * detach() СЃРёРЅС…СЂРѕРЅРЅРѕ (РґРѕ РїРµСЂРІРѕРіРѕ await) СЂРІС‘С‚ СЃРµСЃСЃРёСЋ: in-flight detach РЅРµ
//      РјРѕР¶РµС‚ РѕР±РЅСѓР»РёС‚СЊ С‚СЂР°РЅСЃРїРѕСЂС‚, РїРѕСЃС‚Р°РІР»РµРЅРЅС‹Р№ Р±РѕР»РµРµ РїРѕР·РґРЅРёРј attach();
//    * peer-confirmed E2EE-РіРµР№С‚ Рё NXEK-РєРѕРЅРІРµСЂС‚ СЂР°Р±РѕС‚Р°СЋС‚ С‚Р°Рє Р¶Рµ, РєР°Рє СЂР°РЅСЊС€Рµ, вЂ”
//      С‚РµСЃС‚С‹ РІ СЌС‚РѕРј С„Р°Р№Р»Рµ РїСЂРѕС…РѕРґСЏС‚ С‡РµСЂРµР· attach-РїСѓС‚СЊ Рё РіРµР№С‚ РЅРµ РѕР±С…РѕРґСЏС‚.
//
//  РџР»Р°С‚С„РѕСЂРјРµРЅРЅС‹Рµ СЂРµР°Р»РёР·Р°С†РёРё Р·Р°РјРµРЅРµРЅС‹ РїСЂРѕС‚РѕРєРѕР»Р°РјРё РёР·
//  ios/Nexus/CallsCore/NXCallPlatform.swift; Р¶РёРІРѕРіРѕ backend/LiveKit Р·РґРµСЃСЊ РЅРµС‚
//  Рё Р±С‹С‚СЊ РЅРµ РјРѕР¶РµС‚, РїРѕСЌС‚РѕРјСѓ РїСЂРѕРІРµСЂСЏРµС‚СЃСЏ СЂРѕРІРЅРѕ РєРѕРЅС‚СЂР°РєС‚ Р¶РёР·РЅРµРЅРЅРѕРіРѕ С†РёРєР»Р°,
//  Р° РЅРµ Р·РІСѓРє РЅР° СѓСЃС‚СЂРѕР№СЃС‚РІРµ.
//

import Foundation
import XCTest
@testable import Nexus

@MainActor
final class CallLifecycleTests: XCTestCase {

    // MARK: - JSON-С…РµР»РїРµСЂС‹

    private func makeChat(id: String = "chat-1") throws -> APIChat {
        let json = """
        {"id":"\(id)","type":"direct","title":null,
         "peer":{"id":"u2","username":"boris","display_name":"Р‘РѕСЂРёСЃ","avatar_url":null,"verified":true},
         "unread_count":0,"last_seq":0,"last_message":null,"created_at":null}
        """
        return try JSONDecoder().decode(APIChat.self, from: Data(json.utf8))
    }

    private func makeUser(id: String = "u-1") throws -> APIUser {
        let json = """
        {"id":"\(id)","username":"alice","display_name":"РђР»РёСЃР°","bio":null,
         "avatar_url":null,"official":false,"verified":true,"blocked":false,
         "created_at":null}
        """
        return try JSONDecoder().decode(APIUser.self, from: Data(json.utf8))
    }

    private func callJSON(id: String,
                          chatID: String = "chat-1",
                          kind: String = "audio",
                          status: String = "ringing",
                          initiator: String = "u2",
                          withLiveKit: Bool = false,
                          endReason: String? = nil,
                          ringExpiresAt: String = "2099-01-01T00:00:00Z") -> String {
        let reason = endReason.map { "\"\($0)\"" } ?? "null"
        let livekit = withLiveKit
            ? #", "livekit":{"url":"wss:\/\/sfu.example\/livekit","token":"token-device","room":"\#(id)","identity":"device-1","expires_at":"2026-12-12T12:10:00Z"}"#
            : ""
        return """
        {"call_id":"\(id)","chat_id":"\(chatID)","initiator_id":"\(initiator)",
         "kind":"\(kind)","status":"\(status)","started_at":"2026-12-12T12:00:00Z",
         "answered_at":null,"ended_at":null,"end_reason":\(reason),
         "ring_expires_at":"\(ringExpiresAt)","peer":null\(livekit)}
        """
    }

    private func decodeCall(_ json: String) throws -> APICall {
        try JSONDecoder().decode(APICall.self, from: Data(json.utf8))
    }

    private func historyPage(ids: [String]) throws -> APICallHistoryPage {
        let calls = ids.map { callJSON(id: $0, status: "ended") }.joined(separator: ",")
        let json = "{\"calls\":[\(calls)],\"has_more\":false}"
        return try JSONDecoder().decode(APICallHistoryPage.self, from: Data(json.utf8))
    }

    private func makeAPI() -> APIClient {
        APIClient(baseURL: URL(string: "http://127.0.0.1:1")!)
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
        XCTFail("СѓСЃР»РѕРІРёРµ РЅРµ РЅР°СЃС‚СѓРїРёР»Рѕ Р·Р° \(timeout) СЃ", file: file, line: line)
    }

    // MARK: - РўСЂР°РЅСЃРїРѕСЂС‚-Р·Р°РіР»СѓС€РєР°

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
        private(set) var fetchCallIDs: [String] = []
        private(set) var acceptedIDs: [String] = []
        private(set) var rejectedIDs: [String] = []
        private(set) var cancelledIDs: [String] = []
        private(set) var endedIDs: [String] = []
        private(set) var historyRequests = 0

        /// Р—Р°РґРµСЂР¶РєР°/СЃРёРіРЅР°Р» РґР»СЏ РіРѕРЅРєРё detach: cancelCall В«РІРёСЃРёС‚В» РІ await, РїРѕРєР°
        /// С‚РµСЃС‚ РЅРµ СѓСЃРїРµРµС‚ РІС‹РїРѕР»РЅРёС‚СЊ attach РЅРѕРІРѕРіРѕ РїРѕРєРѕР»РµРЅРёСЏ.
        var cancelDelayNanoseconds: UInt64 = 0
        private(set) var cancelStarted = false

        /// Р—Р°РґРµСЂР¶РєР°/СЃРёРіРЅР°Р» create РґР»СЏ РіРѕРЅРєРё: РѕС‚РІРµС‚ СЃС‚Р°СЂРѕРіРѕ РїРѕРєРѕР»РµРЅРёСЏ РїСЂРёС…РѕРґРёС‚
        /// СѓР¶Рµ РїРѕСЃР»Рµ РІС‹С…РѕРґР° РёР· Р°РєРєР°СѓРЅС‚Р° Рё РЅРѕРІРѕРіРѕ РІС…РѕРґР°.
        var createDelayNanoseconds: UInt64 = 0
        private(set) var createStarted = false

        /// Р—Р°РґРµСЂР¶РєР°/СЃРёРіРЅР°Р» reject. РўРѕР»СЊРєРѕ РґР»СЏ РџР•Р Р’РћР“Рћ reject (РµРіРѕ С€Р»С‘С‚ СЏРІРЅС‹Р№
        /// rejectIncoming), С‡С‚РѕР±С‹ detach() РѕС‚РїСЂР°РІРёР» СЃРІРѕР№ РІС‚РѕСЂРѕР№ reject РјРіРЅРѕРІРµРЅРЅРѕ.
        var rejectDelayNanoseconds: UInt64 = 0
        private(set) var rejectStarted = false

        /// Р—Р°РґРµСЂР¶РєР° РёСЃС‚РѕСЂРёРё: РѕС‚РІРµС‚ СЃС‚Р°СЂРѕРіРѕ РїРѕРєРѕР»РµРЅРёСЏ РґРѕР»Р¶РµРЅ РїСЂРёР№С‚Рё СѓР¶Рµ РїРѕСЃР»Рµ
        /// РІС‹С…РѕРґР° РёР· Р°РєРєР°СѓРЅС‚Р° Рё РЅРѕРІРѕРіРѕ РІС…РѕРґР°.
        var historyDelayNanoseconds: UInt64 = 0
        private(set) var historyStarted = false

        func createCall(chatId: String, kind: APICallKind, clientCallId: String) async throws -> APICall {
            createdChatIDs.append(chatId)
            createStarted = true
            if createDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: createDelayNanoseconds)
            }
            return try createResult.get()
        }

        func fetchCall(id: String) async throws -> APICall {
            fetchCallIDs.append(id)
            return try fetchResult.get()
        }

        func acceptCall(id: String) async throws -> APICall {
            acceptedIDs.append(id)
            return try acceptResult.get()
        }

        func rejectCall(id: String, reason: String?) async throws -> APICall {
            let isFirstReject = rejectedIDs.isEmpty
            rejectedIDs.append(id)
            rejectStarted = true
            if isFirstReject, rejectDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: rejectDelayNanoseconds)
            }
            return try rejectResult.get()
        }

        func cancelCall(id: String) async throws -> APICall {
            cancelledIDs.append(id)
            cancelStarted = true
            if cancelDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: cancelDelayNanoseconds)
            }
            return try cancelResult.get()
        }

        func endCall(id: String) async throws -> APICall {
            endedIDs.append(id)
            return try endResult.get()
        }

        func callHistory(before: String?, limit: Int) async throws -> APICallHistoryPage {
            historyRequests += 1
            historyStarted = true
            if historyDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: historyDelayNanoseconds)
            }
            return try historyResult.get()
        }

        func createDirectChat(peerId: String) async throws -> APIChat {
            try directChatResult.get()
        }
    }

    // MARK: - РњРµРґРёР°-РєР»РёРµРЅС‚-Р·Р°РїРёСЃСЊ

    @MainActor
    private final class RecordingMediaClient: NXCallMediaClient {
        var onStateChange: (@MainActor (NXCallMediaState) -> Void)?
        var onRemoteVideoChanged: (@MainActor () -> Void)?
        var onLocalVideoChanged: (@MainActor () -> Void)?
        var onE2EEStateChange: (@MainActor (NXCallE2EEState) -> Void)?
        var isE2EEActive = false

        private(set) var connectedCallID: String?
        private(set) var receivedE2EEKey: Data?
        private(set) var disconnectCount = 0

        func connect(url: URL, token: String, videoEnabled: Bool, callID: String,
                     e2eeKey: Data?) async throws {
            connectedCallID = callID
            receivedE2EEKey = e2eeKey
            onStateChange?(.connecting)
            onStateChange?(.connected)
        }

        func disconnect() async { disconnectCount += 1 }
        func setMicrophone(enabled: Bool) async throws {}
        func setCamera(enabled: Bool) async throws {}
        func flipCamera() async throws {}

        var hasRemoteVideo: Bool { false }
        var hasLocalVideo: Bool { false }

        /// Р­РјСѓР»РёСЂСѓРµС‚ E2EEState.ok РѕС‚ SDK: РєР»СЋС‡ РїРµСЂРµРґР°РЅ в‰  E2EE РїРѕРґС‚РІРµСЂР¶РґС‘РЅ.
        func confirmE2EE() {
            isE2EEActive = true
            onE2EEStateChange?(.active)
        }
    }

    // MARK: - Key provider (MLS-РєРѕРЅС‚СЂР°РєС‚ Р±РµР· Р¶РёРІРѕРіРѕ Rust-СЏРґСЂР°)

    /// РџРѕР»РЅС‹Р№ mock `NXCallE2EEKeyProviding`: export/envelope/accept/retire.
    /// Р“РµР№С‚ РїСЂРѕРІРµСЂСЏРµС‚ РёРјРµРЅРЅРѕ СЌС‚РѕС‚ РєРѕРЅС‚СЂР°РєС‚, РїРѕСЌС‚РѕРјСѓ С‚РµСЃС‚ РЅРµ РїРѕРґРјРµРЅСЏРµС‚ РµРіРѕ.
    @MainActor
    private final class MockCallKeyProvider: NXCallE2EEKeyProviding {
        var key = Data(repeating: 0x11, count: 32)
        var epoch: UInt64 = 1
        private(set) var retireCallIDs: [String] = []
        private(set) var acceptedEnvelopeCount = 0

        func exportCallKeyMaterial(groupId: String, callId: String,
                                   expectedEpoch: UInt64?) throws -> NXCallKeyMaterial {
            NXCallKeyMaterial(rawKey: [UInt8](key), epoch: epoch, callId: callId)
        }

        func callKeyEnvelope(groupId: String, callId: String,
                             expectedEpoch: UInt64?) throws -> Data {
            CallLifecycleTests.makeEnvelopeBytes(groupId: groupId,
                                                 callId: callId,
                                                 epoch: expectedEpoch ?? epoch)
        }

        func acceptCallKeyEnvelope(groupId: String, callId: String,
                                   envelope: Data) throws -> NXCallKeyMaterial {
            acceptedEnvelopeCount += 1
            return NXCallKeyMaterial(rawKey: [UInt8](key),
                                     epoch: epoch,
                                     callId: callId)
        }

        func retireCallKey(callId: String) {
            retireCallIDs.append(callId)
        }
    }

    /// Р—Р°РїРёСЃС‹РІР°СЋС‰РёР№ sender NXEK-РєРѕРЅРІРµСЂС‚РѕРІ: РєР°РЅР°Р» MLS-СЃРѕРѕР±С‰РµРЅРёСЏ РІ С‡Р°С‚.
    @MainActor
    private final class RecordingCallKeySender {
        private(set) var sent: [(bytes: Data, chatID: String)] = []

        func send(_ bytes: Data, chatID: String) async throws {
            sent.append((bytes: bytes, chatID: chatID))
        }
    }

    /// РњРёРЅРёРјР°Р»СЊРЅС‹Р№ v1 NXEK-wire (docs/calls/E2EE.md В§4.1): РјР°РіРёСЏ/РІРµСЂСЃРёСЏ/РІРёРґ,
    /// epoch, u16-РґР»РёРЅС‹ id, id Рё 96 Р±Р°Р№С‚ roster/key/confirmation.
    static func makeEnvelopeBytes(groupId: String, callId: String, epoch: UInt64) -> Data {
        let group = Array(groupId.utf8)
        let call = Array(callId.utf8)
        var out: [UInt8] = Array("NXEK".utf8) + [1, 1]
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((epoch >> UInt64(shift)) & 0xFF))
        }
        out.append(UInt8((group.count >> 8) & 0xFF))
        out.append(UInt8(group.count & 0xFF))
        out.append(UInt8((call.count >> 8) & 0xFF))
        out.append(UInt8(call.count & 0xFF))
        out.append(contentsOf: group)
        out.append(contentsOf: call)
        out.append(contentsOf: [UInt8](repeating: 0xAA, count: 96))
        return Data(out)
    }

    /// Р”РѕСЃС‚Р°РІР»СЏРµС‚ В«РєРѕРЅРІРµСЂС‚ СЃРѕР±РµСЃРµРґРЅРёРєР°В» С‡РµСЂРµР· РЅР°СЃС‚РѕСЏС‰РёР№ entry point СЃРµСЂРІРёСЃР°,
    /// РЅРµ РїРѕРґРјРµРЅСЏСЏ peer-confirmed РіРµР№С‚.
    @discardableResult
    private func deliverPeerEnvelope(_ service: NXCallService,
                                     epoch: UInt64? = nil) -> Bool {
        guard let callID = service.session?.callID,
              let chatID = service.session?.chatID,
              !callID.isEmpty, !chatID.isEmpty else { return false }
        let bytes = Self.makeEnvelopeBytes(groupId: chatID,
                                           callId: callID,
                                           epoch: epoch ?? service.installedE2EEKeyEpoch)
        guard let envelope = CryptoBridge.parseCallKeyEnvelope(bytes) else { return false }
        return service.handleCallKeyPayload(bytes, envelope: envelope)
    }

    // MARK: - CallKit / Р°СѓРґРёРѕ-Р·Р°РіР»СѓС€РєРё

    @MainActor
    private final class RecordingCallKit: NXCallPlatformNotifications {
        /// false вЂ” СЃРёСЃС‚РµРјРЅРѕРіРѕ СЌРєСЂР°РЅР° РЅРµС‚: СЃРµСЂРІРёСЃ Р°РєС‚РёРІРёСЂСѓРµС‚ Р°СѓРґРёРѕ СЃР°Рј.
        var reportsAvailable = false
        private(set) var incomingReports: [String] = []
        private(set) var outgoingReports: [String] = []
        private(set) var connectedReports: [String] = []
        private(set) var endedReports: [(callID: String, reason: NXCallEndReason)] = []
        private(set) var requestedAnswers: [String] = []
        private(set) var resetCount = 0

        func reportIncoming(callID: String, peerName: String, hasVideo: Bool) -> Bool {
            incomingReports.append(callID)
            return reportsAvailable
        }

        func updateIncoming(callID: String, peerName: String, hasVideo: Bool?) {}
        func reportOutgoing(callID: String, peerName: String, hasVideo: Bool) -> Bool {
            outgoingReports.append(callID)
            return reportsAvailable
        }

        func reportConnected(callID: String) { connectedReports.append(callID) }
        func reportEnded(callID: String, reason: NXCallEndReason) {
            endedReports.append((callID, reason))
        }

        func requestAnswer(callID: String) { requestedAnswers.append(callID) }
        func syncMuted(callID: String, muted: Bool) {}
        func reset() { resetCount += 1 }
    }

    @MainActor
    private final class RecordingAudioSession: NXCallPlatformAudio {
        var onRouteChange: (@MainActor (NXCallAudioRoute) -> Void)?
        var onInterruption: (@MainActor (NXCallAudioInterruption) -> Void)?
        private(set) var preparedVideos: [Bool] = []
        private(set) var activationAttempts = 0
        private(set) var deactivationCount = 0
        private(set) var manuallyActivated = false

        var isMediaAudioReady: Bool { manuallyActivated }

        func prepareForCall(isVideo: Bool) { preparedVideos.append(isVideo) }

        func activateForMedia(isVideo: Bool) throws {
            activationAttempts += 1
            manuallyActivated = true
        }

        func deactivateForMedia() {
            deactivationCount += 1
            manuallyActivated = false
        }

        func refreshRoute() -> NXCallAudioRoute { .receiver }

        func setSpeaker(enabled: Bool) throws -> NXCallAudioRoute {
            enabled ? .speaker : .receiver
        }
    }

    // MARK: - РЎР±РѕСЂРєР° СЃРµСЂРІРёСЃР°

    private func makePlatform(media: RecordingMediaClient,
                              callKit: RecordingCallKit,
                              audio: RecordingAudioSession) -> NXCallPlatform {
        NXCallPlatform(mediaFactory: { _ in media },
                       audio: audio,
                       notifications: callKit,
                       haptics: NXCallPlatformHapticsNoop())
    }

    /// РЎРµСЂРІРёСЃ, СЃРѕР±СЂР°РЅРЅС‹Р№ РєР°Рє production-СЃРёРЅРіР»С‚РѕРЅ: Р±РµР· С‚СЂР°РЅСЃРїРѕСЂС‚Р°, С‚Рѕ РµСЃС‚СЊ РґРѕ
    /// attach() РѕРЅ С‡РµСЃС‚РЅРѕ В«РЅРµ РїРѕРґРєР»СЋС‡С‘РЅ Рє СЃРµСЃСЃРёРёВ».
    private func makeUnattachedService(media: RecordingMediaClient,
                                       callKit: RecordingCallKit,
                                       audio: RecordingAudioSession) -> NXCallService {
        NXCallService(transport: nil,
                      platform: makePlatform(media: media, callKit: callKit, audio: audio))
    }

    // MARK: - attach в†’ startCall

    /// Р“Р»Р°РІРЅС‹Р№ СЃС†РµРЅР°СЂРёР№: РїРѕСЃР»Рµ attach() С‚РѕС‚ Р¶Рµ startCall(), РєРѕС‚РѕСЂС‹Р№ РЅР° СЂРµР°Р»СЊРЅРѕРј
    /// СѓСЃС‚СЂРѕР№СЃС‚РІРµ РїР°РґР°Р» СЃ В«РЎРµСЃСЃРёСЏ РµС‰С‘ РЅРµ РіРѕС‚РѕРІР°В», РґРѕС…РѕРґРёС‚ РґРѕ СЃРµСЂРІРµСЂР° С‡РµСЂРµР·
    /// С‚СЂР°РЅСЃРїРѕСЂС‚ РїРѕРґРєР»СЋС‡С‘РЅРЅРѕР№ СЃРµСЃСЃРёРё Рё РіРѕС‚РѕРІРёС‚ Р°СѓРґРёРѕСЃРµСЃСЃРёСЋ.
    func testAttachEnablesStartCallOnLiveTransport() async throws {
        let transport = MockCallTransport()
        transport.createResult = .success(try decodeCall(callJSON(id: "call-attach-1")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let provider = MockCallKeyProvider()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        XCTAssertEqual(service.attachmentState, .awaitingSession)
        XCTAssertFalse(service.isAttached)
        XCTAssertEqual(service.attachmentGeneration, 0)
        XCTAssertNil(service.testingTransport)
        XCTAssertNil(service.testingMe)

        service.attach(api: makeAPI(),
                       me: try makeUser(),
                       keyProvider: provider,
                       transport: transport)

        XCTAssertTrue(service.isAttached)
        XCTAssertEqual(service.attachmentState, .attached)
        XCTAssertEqual(service.attachmentGeneration, 1)
        XCTAssertNotNil(service.testingTransport)
        XCTAssertEqual(service.testingMe?.id, "u-1")

        service.startCall(chat: try makeChat(), kind: .audio)
        XCTAssertEqual(service.phase, .outgoing,
                       "РїРѕРґРєР»СЋС‡С‘РЅРЅС‹Р№ СЃРµСЂРІРёСЃ РѕР±СЏР·Р°РЅ РЅР°С‡РёРЅР°С‚СЊ Р·РІРѕРЅРѕРє, Р° РЅРµ РїРѕРєР°Р·С‹РІР°С‚СЊ РѕС€РёР±РєСѓ СЃРµСЃСЃРёРё")
        await waitUntil { service.session?.callID == "call-attach-1" }
        XCTAssertEqual(transport.createdChatIDs, ["chat-1"])
        XCTAssertEqual(audio.preparedVideos, [false],
                       "Р°СѓРґРёРѕСЃРµСЃСЃРёСЏ РіРѕС‚РѕРІРёС‚СЃСЏ С‚РѕР»СЊРєРѕ РїРѕСЃР»Рµ РїСЂРѕРІРµСЂРєРё РїРѕРґРєР»СЋС‡РµРЅРёСЏ")
    }

    // MARK: - startCall РґРѕ attach

    /// Р”Рѕ attach() startCall() РѕР±СЏР·Р°РЅ РѕС‚РєР°Р·Р°С‚СЊ СЃСЂР°Р·Сѓ, С‚РѕС‡РЅРѕР№ РїСЂРёС‡РёРЅРѕР№
    /// (В«СЃРµСЂРІРёСЃ Р·РІРѕРЅРєРѕРІ РµС‰С‘ РЅРµ РїРѕРґРєР»СЋС‡С‘РЅВ»), РЅРµ РЅР°С‡РёРЅР°СЏ РЅРё РјРµРґРёР°, РЅРё Р°СѓРґРёРѕ,
    /// РЅРё REST-Р·Р°РїСЂРѕСЃР°, вЂ” Рё РќР• РїСЂРѕСЃРёС‚СЊ В«РІРѕР№С‚Рё Р·Р°РЅРѕРІРѕВ»: СЃРµСЃСЃРёСЏ РІРѕСЃСЃС‚Р°РЅР°РІР»РёРІР°РµС‚СЃСЏ.
    func testStartCallBeforeAttachFailsPreciselyAndStartsNoMedia() throws {
        let transport = MockCallTransport()
        transport.createResult = .success(try decodeCall(callJSON(id: "call-should-not-exist")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.startCall(chat: try makeChat(), kind: .audio)

        XCTAssertEqual(service.phase, .failed)
        XCTAssertEqual(service.failure?.title, "Р—РІРѕРЅРєРё РЅРµРґРѕСЃС‚СѓРїРЅС‹")
        let message = try XCTUnwrap(service.failure?.message)
        XCTAssertTrue(message.contains("РЅРµ РїРѕРґРєР»СЋС‡С‘РЅ"),
                      "РїСЂРёС‡РёРЅР° РѕР±СЏР·Р°РЅР° РЅР°Р·С‹РІР°С‚СЊ РЅРµРїРѕРґРєР»СЋС‡С‘РЅРЅС‹Р№ СЃРµСЂРІРёСЃ Р·РІРѕРЅРєРѕРІ: \(message)")
        XCTAssertFalse(message.contains("Р’РѕР№РґРёС‚Рµ Р·Р°РЅРѕРІРѕ") || message.contains("Р’РѕР№РґРёС‚Рµ СЃРЅРѕРІР°"),
                       "РґРѕ attach() СЃРµСЃСЃРёСЏ РІРѕСЃСЃС‚Р°РЅР°РІР»РёРІР°РµС‚СЃСЏ вЂ” РїСЂРѕСЃРёС‚СЊ РІС…РѕРґ РЅРµР»СЊР·СЏ: \(message)")
        XCTAssertNil(service.session)
        XCTAssertTrue(transport.createdChatIDs.isEmpty, "РґРѕ РїРѕРґРєР»СЋС‡РµРЅРёСЏ СЃРµСЃСЃРёРё REST-Р·Р°РїСЂРѕСЃ РЅРµ СѓС…РѕРґРёС‚")
        XCTAssertTrue(audio.preparedVideos.isEmpty, "РґРѕ РїРѕРґРєР»СЋС‡РµРЅРёСЏ СЃРµСЃСЃРёРё Р°СѓРґРёРѕСЃРµСЃСЃРёСЏ РЅРµ РіРѕС‚РѕРІРёС‚СЃСЏ")
        XCTAssertNil(media.connectedCallID, "РґРѕ РїРѕРґРєР»СЋС‡РµРЅРёСЏ СЃРµСЃСЃРёРё РјРµРґРёР° РЅРµ РїРѕРґРЅРёРјР°РµС‚СЃСЏ")
        XCTAssertNil(service.testingTransport)

        // Р’С‚РѕСЂРѕР№ РїСѓС‚СЊ СЃС‚Р°СЂС‚Р° Р·РІРѕРЅРєР° (РёР· РїСЂРѕС„РёР»СЏ) РѕР±СЏР·Р°РЅ РѕС‚РєР°Р·Р°С‚СЊ С‚Р°Рє Р¶Рµ С‚РѕС‡РЅРѕ.
        service.dismiss()
        service.startCall(with: try makeUser(), kind: .audio, existingChat: nil)
        XCTAssertEqual(service.phase, .failed)
        XCTAssertTrue(service.failure?.message.contains("РЅРµ РїРѕРґРєР»СЋС‡С‘РЅ") == true,
                      "startCall(with:) РґРѕ attach() РѕР±СЏР·Р°РЅ РЅР°Р·РІР°С‚СЊ РЅР°СЃС‚РѕСЏС‰СѓСЋ РїСЂРёС‡РёРЅСѓ")
        XCTAssertTrue(transport.createdChatIDs.isEmpty)
        XCTAssertNil(media.connectedCallID)
    }

    /// РљР°СЂС‚РѕС‡РєР° В«СЃРµСЂРІРёСЃ РµС‰С‘ РЅРµ РїРѕРґРєР»СЋС‡С‘РЅВ» вЂ” РЅРµ С‚РµСЂРјРёРЅР°Р»СЊРЅР°СЏ РѕС€РёР±РєР°: РєР°Рє С‚РѕР»СЊРєРѕ
    /// attach() РїРѕРґРєР»СЋС‡РёР» СЃРµСЃСЃРёСЋ, РѕРЅР° РёСЃС‡РµР·Р°РµС‚ Рё Р·РІРѕРЅРѕРє РјРѕР¶РЅРѕ РїРѕРІС‚РѕСЂРёС‚СЊ.
    func testAttachHealsNotReadyFailureWithoutAutoCalling() async throws {
        let transport = MockCallTransport()
        transport.createResult = .success(try decodeCall(callJSON(id: "call-healed")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.startCall(chat: try makeChat(), kind: .audio)
        XCTAssertEqual(service.phase, .failed)
        XCTAssertTrue(transport.createdChatIDs.isEmpty)

        service.attach(api: makeAPI(), me: try makeUser(), transport: transport)

        XCTAssertEqual(service.phase, .idle, "attach СЃРЅРёРјР°РµС‚ СѓСЃС‚Р°СЂРµРІС€СѓСЋ РєР°СЂС‚РѕС‡РєСѓ В«РЅРµ РїРѕРґРєР»СЋС‡С‘РЅВ»")
        XCTAssertNil(service.failure)
        XCTAssertTrue(transport.createdChatIDs.isEmpty, "attach РЅРµ РЅР°С‡РёРЅР°РµС‚ Р·РІРѕРЅРѕРє СЃР°Рј")

        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-healed" }
        XCTAssertEqual(transport.createdChatIDs, ["chat-1"],
                       "РїРѕСЃР»Рµ attach РїРѕРІС‚РѕСЂРЅРѕРµ РЅР°Р¶Р°С‚РёРµ РѕР±СЏР·Р°РЅРѕ РґРѕР№С‚Рё РґРѕ СЃРµСЂРІРµСЂР°")
    }

    /// РџРѕСЃР»Рµ СЂРµР°Р»СЊРЅРѕРіРѕ РІС‹С…РѕРґР° (detach) РїСЂРѕСЃРёС‚СЊ РІРѕР№С‚Рё вЂ” РїСЂР°РІРёР»СЊРЅРѕ Рё СЌС‚Рѕ
    /// РµРґРёРЅСЃС‚РІРµРЅРЅС‹Р№ СЃР»СѓС‡Р°Р№ С‚Р°РєРѕРіРѕ С‚РµРєСЃС‚Р°.
    func testStartCallAfterDetachReportsSignedOut() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)
        service.attach(api: makeAPI(), me: try makeUser(), transport: transport)

        await service.detach()

        XCTAssertEqual(service.attachmentState, .signedOut)
        XCTAssertFalse(service.isAttached)
        XCTAssertNil(service.testingTransport)

        service.startCall(chat: try makeChat(), kind: .audio)
        XCTAssertEqual(service.phase, .failed)
        let message = try XCTUnwrap(service.failure?.message)
        XCTAssertTrue(message.contains("Р’РѕР№РґРёС‚Рµ"),
                      "РїРѕСЃР»Рµ СЂРµР°Р»СЊРЅРѕРіРѕ РІС‹С…РѕРґР° РїСЂРёС‡РёРЅРѕР№ РѕР±СЏР·Р°РЅ Р±С‹С‚СЊ РІС…РѕРґ: \(message)")
        XCTAssertTrue(transport.createdChatIDs.isEmpty,
                      "РїРѕСЃР»Рµ РІС‹С…РѕРґР° Р·РІРѕРЅРѕРє РЅРµ РґРѕР»Р¶РµРЅ СѓР№С‚Рё СЃРѕ СЃС‚Р°СЂС‹Рј С‚СЂР°РЅСЃРїРѕСЂС‚РѕРј")
    }

    /// detach() СЃСЂР°Р·Сѓ РїРѕСЃР»Рµ attach() (Р±РµР· РѕР¶РёРґР°РЅРёР№ РјРµР¶РґСѓ РІС‹Р·РѕРІР°РјРё) РѕР±СЏР·Р°РЅ
    /// Р·Р°РєРѕРЅС‡РёС‚СЊСЃСЏ detached: СЂРµР°Р»СЊРЅС‹Р№ РІС‹С…РѕРґ СЃРёР»СЊРЅРµРµ С‚РѕР»СЊРєРѕ С‡С‚Рѕ РїРѕСЃС‚Р°РІР»РµРЅРЅРѕРіРѕ
    /// РїРѕРґРєР»СЋС‡РµРЅРёСЏ, Рё С‚СЂР°РЅСЃРїРѕСЂС‚ РЅРµ РёРјРµРµС‚ РїСЂР°РІР° РѕСЃС‚Р°С‚СЊСЃСЏ РІ СЃРµСЂРІРёСЃРµ.
    func testDetachImmediatelyAfterAttachLeavesDetached() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.attach(api: makeAPI(), me: try makeUser(), transport: transport)
        XCTAssertTrue(service.isAttached)
        XCTAssertEqual(service.attachmentGeneration, 1)

        await service.detach()

        XCTAssertEqual(service.attachmentState, .signedOut)
        XCTAssertFalse(service.isAttached)
        XCTAssertNil(service.testingTransport)
        XCTAssertEqual(service.attachmentGeneration, 2,
                       "detach РѕР±СЏР·Р°РЅ РЅР°С‡Р°С‚СЊ РЅРѕРІРѕРµ РїРѕРєРѕР»РµРЅРёРµ РїРѕРґРєР»СЋС‡РµРЅРёСЏ")
    }

    // MARK: - detach: РѕС‡РёСЃС‚РєР°

    /// detach() СЂРІС‘С‚ РІСЃС‘, С‡С‚Рѕ РїСЂРёРЅР°РґР»РµР¶Р°Р»Рѕ СЃРµСЃСЃРёРё: С‚СЂР°РЅСЃРїРѕСЂС‚, me, MLS-РїСЂРѕРІР°Р№РґРµСЂ,
    /// sender РєРѕРЅРІРµСЂС‚РѕРІ, РёСЃС‚РѕСЂРёСЋ, РјРµРґРёР°; Р°РєС‚РёРІРЅС‹Р№ Р·РІРѕРЅРѕРє Р·Р°РІРµСЂС€Р°РµС‚СЃСЏ РЅР° СЃРµСЂРІРµСЂРµ,
    /// РєР»СЋС‡ СЂРµС‚РёСЂСѓРµС‚СЃСЏ, CallKit/Р°СѓРґРёРѕ РіР°СЃСЏС‚СЃСЏ.
    func testDetachClearsTransportProviderSenderAndEndsCall() async throws {
        let transport = MockCallTransport()
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: "call-detach", status: "active", withLiveKit: true)))
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-detach", status: "ended", endReason: "hangup")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.attach(api: makeAPI(),
                       me: try makeUser(),
                       keyProvider: provider,
                       callKeySender: { bytes, chatID in
                           try await sender.send(bytes, chatID: chatID)
                       },
                       transport: transport)
        XCTAssertNotNil(service.testingKeyProvider)
        XCTAssertNotNil(service.testingCallKeySender)
        XCTAssertNotNil(service.testingMe)

        // Р’С…РѕРґСЏС‰РёР№ РїСЂРёРЅСЏС‚ Рё РјРµРґРёР° РїРѕРґРєР»СЋС‡РµРЅРѕ: detach РґРѕР»Р¶РµРЅ РїРѕРіР°СЃРёС‚СЊ Р¶РёРІРѕР№ Р·РІРѕРЅРѕРє.
        service.handleRealtimeEvent(type: "call.invite",
                                    call: try decodeCall(callJSON(id: "call-detach")),
                                    fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)
        service.acceptIncoming()
        await waitUntil { media.connectedCallID == "call-detach" }
        XCTAssertEqual(service.phase, .connecting)
        let generationBeforeDetach = service.attachmentGeneration

        await service.detach()

        XCTAssertEqual(service.attachmentState, .signedOut)
        XCTAssertFalse(service.isAttached)
        XCTAssertGreaterThan(service.attachmentGeneration, generationBeforeDetach,
                             "detach РѕР±СЏР·Р°РЅ РЅР°С‡Р°С‚СЊ РЅРѕРІРѕРµ РїРѕРєРѕР»РµРЅРёРµ РїРѕРґРєР»СЋС‡РµРЅРёСЏ")
        XCTAssertNil(service.testingTransport, "detach РЅРµ РёРјРµРµС‚ РїСЂР°РІР° РѕСЃС‚Р°РІР»СЏС‚СЊ СЃС‚Р°СЂС‹Р№ С‚СЂР°РЅСЃРїРѕСЂС‚")
        XCTAssertNil(service.testingMe)
        XCTAssertNil(service.testingKeyProvider, "detach РѕР±СЏР·Р°РЅ РѕС‡РёС‰Р°С‚СЊ MLS-РїСЂРѕРІР°Р№РґРµСЂР°")
        XCTAssertNil(service.testingCallKeySender, "detach РѕР±СЏР·Р°РЅ РѕС‡РёС‰Р°С‚СЊ sender РєРѕРЅРІРµСЂС‚РѕРІ")
        XCTAssertEqual(service.phase, .idle)
        XCTAssertNil(service.session)
        XCTAssertTrue(service.history.isEmpty)
        XCTAssertEqual(transport.endedIDs, ["call-detach"],
                       "Р¶РёРІРѕР№ Р·РІРѕРЅРѕРє РѕР±СЏР·Р°РЅ Р·Р°РІРµСЂС€РёС‚СЊСЃСЏ РЅР° СЃРµСЂРІРµСЂРµ")
        await waitUntil { media.disconnectCount >= 1 }
        XCTAssertGreaterThanOrEqual(audio.deactivationCount, 1,
                                    "Р°СѓРґРёРѕСЃРµСЃСЃРёСЏ РѕР±СЏР·Р°РЅР° РѕСЃРІРѕР±РѕРґРёС‚СЊСЃСЏ РїРѕСЃР»Рµ РІС‹С…РѕРґР°")
        XCTAssertTrue(provider.retireCallIDs.contains("call-detach"),
                      "РєР»СЋС‡ Р·РІРѕРЅРєР° РѕР±СЏР·Р°РЅ Р±С‹С‚СЊ СЂРµС‚РёСЂРѕРІР°РЅ РїСЂРё РІС‹С…РѕРґРµ")
    }

    // MARK: - attach/detach РіРѕРЅРєРё

    /// attach() РІРѕ РІСЂРµРјСЏ СѓР¶Рµ РЅР°С‡Р°РІС€РµРіРѕСЃСЏ detach(): СЃРёРЅС…СЂРѕРЅРЅР°СЏ С‡Р°СЃС‚СЊ detach
    /// РІС‹РїРѕР»РЅРёР»Р°СЃСЊ РґРѕ await, Р° РµРіРѕ С…РІРѕСЃС‚ (Р·Р°РІРµСЂС€РµРЅРёРµ СЃС‚Р°СЂРѕРіРѕ Р·РІРѕРЅРєР°) РЅРµ РёРјРµРµС‚
    /// РїСЂР°РІР° СЃРЅСЏС‚СЊ С‚СЂР°РЅСЃРїРѕСЂС‚/РїСЂРѕРІР°Р№РґРµСЂР° РЅРѕРІРѕР№ СЃРµСЃСЃРёРё.
    func testAttachDuringInFlightDetachKeepsNewSession() async throws {
        let slowOld = MockCallTransport()
        slowOld.createResult = .success(try decodeCall(callJSON(id: "call-old")))
        slowOld.cancelResult = .success(try decodeCall(
            callJSON(id: "call-old", status: "ended", endReason: "canceled")))
        slowOld.cancelDelayNanoseconds = 300_000_000
        let fresh = MockCallTransport()
        fresh.createResult = .success(try decodeCall(callJSON(id: "call-new")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let provider = MockCallKeyProvider()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.attach(api: makeAPI(), me: try makeUser(), transport: slowOld)
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-old" }

        // detach СѓС…РѕРґРёС‚ РІ await РЅР° cancelCall СЃС‚Р°СЂРѕРіРѕ Р·РІРѕРЅРєР°.
        let detachTask = Task { @MainActor in
            await service.detach()
        }
        await waitUntil { slowOld.cancelStarted }

        // Р‘С‹СЃС‚СЂС‹Р№ РїРѕРІС‚РѕСЂРЅС‹Р№ РІС…РѕРґ, РїРѕРєР° detach РµС‰С‘ РЅРµ Р·Р°РІРµСЂС€РёР»СЃСЏ.
        service.attach(api: makeAPI(),
                       me: try makeUser(),
                       keyProvider: provider,
                       transport: fresh)
        XCTAssertTrue(service.isAttached)
        XCTAssertEqual(service.attachmentGeneration, 3,
                       "attach РІРѕ РІСЂРµРјСЏ detach РѕР±СЏР·Р°РЅ РЅР°С‡Р°С‚СЊ РЅРѕРІРѕРµ РїРѕРєРѕР»РµРЅРёРµ")

        await detachTask.value

        XCTAssertTrue(service.isAttached,
                      "С…РІРѕСЃС‚ detach РЅРµ РёРјРµРµС‚ РїСЂР°РІР° СЃРЅРёРјР°С‚СЊ РЅРѕРІРѕРµ РїРѕРґРєР»СЋС‡РµРЅРёРµ")
        XCTAssertEqual(service.attachmentState, .attached)
        XCTAssertNotNil(service.testingTransport)
        XCTAssertNotNil(service.testingKeyProvider,
                        "С…РІРѕСЃС‚ detach РЅРµ РёРјРµРµС‚ РїСЂР°РІР° РѕС‡РёС‰Р°С‚СЊ РїСЂРѕРІР°Р№РґРµСЂР° РЅРѕРІРѕР№ СЃРµСЃСЃРёРё")

        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-new" }
        XCTAssertEqual(fresh.createdChatIDs, ["chat-1"],
                       "РЅРѕРІС‹Р№ Р·РІРѕРЅРѕРє РѕР±СЏР·Р°РЅ СѓР№С‚Рё РІ С‚СЂР°РЅСЃРїРѕСЂС‚ РЅРѕРІРѕР№ СЃРµСЃСЃРёРё")
        XCTAssertEqual(slowOld.createdChatIDs, ["chat-1"],
                       "РІ С‚СЂР°РЅСЃРїРѕСЂС‚Рµ СЃС‚Р°СЂРѕР№ СЃРµСЃСЃРёРё РЅРµ РґРѕР»Р¶РЅРѕ Р±С‹С‚СЊ РЅРѕРІРѕРіРѕ Р·РІРѕРЅРєР°")
        XCTAssertEqual(slowOld.cancelledIDs, ["call-old"],
                       "СЃС‚Р°СЂС‹Р№ Р·РІРѕРЅРѕРє РѕР±СЏР·Р°РЅ Р·Р°РІРµСЂС€РёС‚СЊСЃСЏ СЂРѕРІРЅРѕ РѕРґРёРЅ СЂР°Р·")
    }

    /// РћС‚РІРµС‚ createCall СЃС‚Р°СЂРѕРіРѕ РїРѕРєРѕР»РµРЅРёСЏ, РїСЂРёС€РµРґС€РёР№ СѓР¶Рµ РїРѕСЃР»Рµ detach Рё РЅРѕРІРѕРіРѕ
    /// РІС…РѕРґР°, РЅРµ РёРјРµРµС‚ РїСЂР°РІР° РїРµСЂРµРїРёСЃР°С‚СЊ РЅРѕРІСѓСЋ СЃРµСЃСЃРёСЋ Рё РЅРµ РґРѕР»Р¶РµРЅ РѕСЃС‚Р°РІРёС‚СЊ
    /// Р·РІРѕРЅРѕРє Р·РІРµРЅСЏС‰РёРј РЅР° СЃРµСЂРІРµСЂРµ.
    func testInFlightCreateFromOldSessionCannotHijackNewSession() async throws {
        let slowOld = MockCallTransport()
        slowOld.createResult = .success(try decodeCall(callJSON(id: "call-old-create")))
        slowOld.createDelayNanoseconds = 300_000_000
        slowOld.cancelResult = .success(try decodeCall(
            callJSON(id: "call-old-create", status: "ended", endReason: "canceled")))
        let fresh = MockCallTransport()
        fresh.createResult = .success(try decodeCall(callJSON(id: "call-new-create")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.attach(api: makeAPI(), me: try makeUser(), transport: slowOld)
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { slowOld.createStarted }
        XCTAssertNil(service.session?.callID, "СЃРµСЂРІРµСЂРЅС‹Р№ call_id РµС‰С‘ РЅРµ РїРѕР»СѓС‡РµРЅ")

        // Р’С‹С…РѕРґ РёР· Р°РєРєР°СѓРЅС‚Р°, РїРѕРєР° create РІРёСЃРёС‚ РІ РѕС‚РІРµС‚Рµ СЃРµСЂРІРµСЂР°, Р·Р°С‚РµРј РЅРѕРІС‹Р№ РІС…РѕРґ.
        await service.detach()
        service.attach(api: makeAPI(), me: try makeUser(), transport: fresh)
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-new-create" }

        // РЎС‚Р°СЂС‹Р№ РѕС‚РІРµС‚ РїСЂРёС…РѕРґРёС‚ СѓР¶Рµ РїРѕСЃР»Рµ РЅРѕРІРѕРіРѕ РІС…РѕРґР°.
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(service.session?.callID, "call-new-create",
                       "РѕС‚РІРµС‚ СЃС‚Р°СЂРѕРіРѕ create РЅРµ РёРјРµРµС‚ РїСЂР°РІР° РїРµСЂРµРїРёСЃР°С‚СЊ РЅРѕРІСѓСЋ СЃРµСЃСЃРёСЋ")
        XCTAssertEqual(service.phase, .outgoing)
        XCTAssertEqual(slowOld.cancelledIDs, ["call-old-create"],
                       "СЃС‚Р°СЂС‹Р№ Р·РІРѕРЅРѕРє РѕР±СЏР·Р°РЅ Р±С‹С‚СЊ РїРѕРіР°С€РµРЅ РЅР° СЃРµСЂРІРµСЂРµ, Р° РЅРµ Р·РІРµРЅРµС‚СЊ")
        XCTAssertEqual(fresh.createdChatIDs, ["chat-1"])
    }

    /// РћС‚РІРµС‚ reject СЃС‚Р°СЂРѕРіРѕ РїРѕРєРѕР»РµРЅРёСЏ РЅРµ РёРјРµРµС‚ РїСЂР°РІР° Р·Р°РєСЂС‹С‚СЊ РєР°СЂС‚РѕС‡РєРѕР№
    /// В«РѕС‚РєР»РѕРЅС‘РЅВ» РЅРѕРІС‹Р№ РІС…РѕРґСЏС‰РёР№ Р·РІРѕРЅРѕРє РЅРѕРІРѕР№ СЃРµСЃСЃРёРё.
    func testInFlightRejectFromOldSessionCannotCloseNewIncomingCall() async throws {
        let oldTransport = MockCallTransport()
        oldTransport.rejectResult = .success(try decodeCall(
            callJSON(id: "call-old-in", status: "declined", endReason: "declined")))
        oldTransport.rejectDelayNanoseconds = 400_000_000
        let freshTransport = MockCallTransport()
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.attach(api: makeAPI(), me: try makeUser(), transport: oldTransport)
        service.handleRealtimeEvent(type: "call.invite",
                                    call: try decodeCall(callJSON(id: "call-old-in")),
                                    fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)
        service.rejectIncoming()
        await waitUntil { oldTransport.rejectStarted }

        // РџРѕРєР° СЃС‚Р°СЂС‹Р№ reject Р»РµС‚РёС‚, СЃРµСЃСЃРёСЏ РјРµРЅСЏРµС‚СЃСЏ Рё РїСЂРёС…РѕРґРёС‚ РЅРѕРІС‹Р№ РІС…РѕРґСЏС‰РёР№.
        await service.detach()
        service.attach(api: makeAPI(), me: try makeUser(), transport: freshTransport)
        service.handleRealtimeEvent(type: "call.invite",
                                    call: try decodeCall(callJSON(id: "call-new-in")),
                                    fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)
        XCTAssertEqual(service.session?.callID, "call-new-in")

        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(service.phase, .incoming,
                       "С…РІРѕСЃС‚ СЃС‚Р°СЂРѕРіРѕ reject РЅРµ РёРјРµРµС‚ РїСЂР°РІР° Р·Р°РєСЂС‹С‚СЊ РЅРѕРІС‹Р№ РІС…РѕРґСЏС‰РёР№")
        XCTAssertEqual(service.session?.callID, "call-new-in")
        XCTAssertEqual(oldTransport.rejectedIDs, ["call-old-in", "call-old-in"],
                       "detach РѕС‚РїСЂР°РІРёР» СЃРІРѕР№ reject СЃС‚Р°СЂРѕРіРѕ Р·РІРѕРЅРєР°")
    }

    /// Р‘С‹СЃС‚СЂР°СЏ РїРѕСЃР»РµРґРѕРІР°С‚РµР»СЊРЅРѕСЃС‚СЊ attach в†’ detach в†’ attach: РєР°Р¶РґРѕРµ РїРѕРєРѕР»РµРЅРёРµ
    /// РІРёРґРЅРѕ РїРѕ generation, СЃС‚Р°СЂС‹Р№ С‚СЂР°РЅСЃРїРѕСЂС‚ РЅРµ РїСЂРѕС‚РµРєР°РµС‚, РїРѕРІС‚РѕСЂРЅС‹Р№ detach
    /// РёРґРµРјРїРѕС‚РµРЅС‚РµРЅ Рё РЅРµ РїР»РѕРґРёС‚ REST-Р·Р°РїСЂРѕСЃРѕРІ.
    func testQuickAttachDetachAttachAndDoubleDetachIsIdempotent() async throws {
        let firstTransport = MockCallTransport()
        firstTransport.createResult = .success(try decodeCall(callJSON(id: "call-first")))
        let secondTransport = MockCallTransport()
        secondTransport.createResult = .success(try decodeCall(callJSON(id: "call-second")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.attach(api: makeAPI(), me: try makeUser(), transport: firstTransport)
        XCTAssertEqual(service.attachmentGeneration, 1)
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-first" }

        await service.detach()
        XCTAssertEqual(service.attachmentGeneration, 2)
        XCTAssertEqual(service.attachmentState, .signedOut)
        XCTAssertEqual(firstTransport.cancelledIDs, ["call-first"])

        service.attach(api: makeAPI(), me: try makeUser(), transport: secondTransport)
        XCTAssertEqual(service.attachmentGeneration, 3)
        XCTAssertTrue(service.isAttached)
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-second" }

        await service.detach()
        XCTAssertEqual(service.attachmentGeneration, 4)
        XCTAssertEqual(secondTransport.cancelledIDs, ["call-second"])
        let generationsAfterFirstDetach = service.attachmentGeneration

        // РџРѕРІС‚РѕСЂРЅС‹Р№ detach: СЃРµСЃСЃРёРё СѓР¶Рµ РЅРµС‚, РЅРёС‡РµРіРѕ РЅРµ РїСЂРѕРёСЃС…РѕРґРёС‚ Рё РЅРёС‡РµРіРѕ РЅРµ С€Р»С‘С‚СЃСЏ.
        await service.detach()
        XCTAssertEqual(service.attachmentGeneration, generationsAfterFirstDetach + 1)
        XCTAssertEqual(firstTransport.cancelledIDs, ["call-first"])
        XCTAssertEqual(secondTransport.cancelledIDs, ["call-second"])
        XCTAssertTrue(secondTransport.endedIDs.isEmpty,
                      "РїРѕРІС‚РѕСЂРЅС‹Р№ detach РЅРµ РґРѕР»Р¶РµРЅ СЃР»Р°С‚СЊ РІС‚РѕСЂРѕР№ РєРѕРЅРµС† Р·РІРѕРЅРєР°")
        XCTAssertNil(service.testingTransport)
        XCTAssertEqual(service.attachmentState, .signedOut)
    }

    // MARK: - re-attach (refresh / foreground / offline restore)

    /// РџРѕРІС‚РѕСЂРЅС‹Р№ attach (token refresh / РІРѕР·РІСЂР°С‚ РёР· С„РѕРЅР°) Р·Р°РјРµРЅСЏРµС‚ С‚СЂР°РЅСЃРїРѕСЂС‚, РЅРѕ
    /// РЅРµ СЃР±СЂР°СЃС‹РІР°РµС‚ Р¶РёРІРѕР№ Р·РІРѕРЅРѕРє: СЃРµСЂРІРµСЂРЅС‹Рµ Р·Р°РїСЂРѕСЃС‹ Р¶РёРІРѕРіРѕ Р·РІРѕРЅРєР° РёРґСѓС‚ СѓР¶Рµ
    /// С‡РµСЂРµР· РЅРѕРІС‹Р№ С‚СЂР°РЅСЃРїРѕСЂС‚, СЃС‚Р°СЂРѕРіРѕ РІ СЃРµСЂРІРёСЃРµ РЅРµ РѕСЃС‚Р°С‘С‚СЃСЏ.
    func testReattachAfterRefreshKeepsActiveCallAndUsesNewTransport() async throws {
        let oldTransport = MockCallTransport()
        oldTransport.createResult = .success(try decodeCall(
            callJSON(id: "call-refresh", withLiveKit: true)))
        let newTransport = MockCallTransport()
        newTransport.fetchResult = .success(try decodeCall(
            callJSON(id: "call-refresh", status: "active", withLiveKit: true)))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let provider = MockCallKeyProvider()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.attach(api: makeAPI(), me: try makeUser(), transport: oldTransport)
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-refresh" }

        // В«Token refresh / foregroundВ»: attach РІС‹Р·С‹РІР°РµС‚СЃСЏ СЃРЅРѕРІР° СЃ РЅРѕРІС‹Рј api.
        service.attach(api: makeAPI(),
                       me: try makeUser(),
                       keyProvider: provider,
                       transport: newTransport)

        XCTAssertTrue(service.isAttached)
        XCTAssertEqual(service.attachmentGeneration, 2)
        XCTAssertEqual(service.session?.callID, "call-refresh",
                       "РїРѕРІС‚РѕСЂРЅС‹Р№ attach РЅРµ РёРјРµРµС‚ РїСЂР°РІР° СЃР±СЂР°СЃС‹РІР°С‚СЊ Р¶РёРІРѕР№ Р·РІРѕРЅРѕРє")
        XCTAssertEqual(service.phase, .outgoing)

        // РЎРѕР±РµСЃРµРґРЅРёРє РїСЂРёРЅСЏР»; WS-СЃРѕР±С‹С‚РёРµ Р±РµР· С‚РѕРєРµРЅР° вЂ” СЃРІРµР¶РёР№ С‚РѕРєРµРЅ РґРѕР±РёСЂР°РµС‚СЃСЏ
        // REST-РѕРїСЂРѕСЃРѕРј СѓР¶Рµ С‡РµСЂРµР· С‚СЂР°РЅСЃРїРѕСЂС‚ РЅРѕРІРѕР№ СЃРµСЃСЃРёРё.
        let accepted = try decodeCall(callJSON(id: "call-refresh", status: "active"))
        service.handleRealtimeEvent(type: "call.accept", call: accepted, fallbackChat: nil)

        await waitUntil { media.connectedCallID == "call-refresh" }
        XCTAssertTrue(newTransport.fetchCallIDs.contains("call-refresh"),
                      "Р¶РёРІРѕР№ Р·РІРѕРЅРѕРє РїРѕСЃР»Рµ refresh РѕР±СЏР·Р°РЅ С…РѕРґРёС‚СЊ С‡РµСЂРµР· РЅРѕРІС‹Р№ С‚СЂР°РЅСЃРїРѕСЂС‚")
        XCTAssertTrue(oldTransport.fetchCallIDs.isEmpty,
                      "СЃС‚Р°СЂС‹Р№ С‚СЂР°РЅСЃРїРѕСЂС‚ РЅРµ РґРѕР»Р¶РµРЅ РїРѕР»СѓС‡Р°С‚СЊ Р·Р°РїСЂРѕСЃС‹ РЅРѕРІРѕРіРѕ РїРѕРєРѕР»РµРЅРёСЏ")
        XCTAssertEqual(media.receivedE2EEKey?.count ?? 0, 32,
                       "E2EE-РєР»СЋС‡ РѕР±СЏР·Р°РЅ РґРѕР№С‚Рё РґРѕ РјРµРґРёР° Рё РїРѕСЃР»Рµ РїРѕРІС‚РѕСЂРЅРѕРіРѕ attach")
    }

    /// РџРѕРІС‚РѕСЂРЅС‹Р№ attach РЅРµ РґСѓР±Р»РёСЂСѓРµС‚ MLSChat-С…СѓРєРё: detach РІРѕР·РІСЂР°С‰Р°РµС‚ СЂРѕРІРЅРѕ С‚РѕРіРѕ
    /// РїСЂРµРґС‹РґСѓС‰РµРіРѕ РІР»Р°РґРµР»СЊС†Р°, РєРѕС‚РѕСЂС‹Р№ Р±С‹Р» РґРѕ РїРµСЂРІРѕРіРѕ attach, Р° РЅРµ СЃРѕР±СЃС‚РІРµРЅРЅС‹Р№
    /// РІР»РѕР¶РµРЅРЅС‹Р№ РѕР±СЂР°Р±РѕС‚С‡РёРє.
    func testReattachDoesNotDuplicateE2EERoutingHandlers() async throws {
        let savedEnvelopeHook = MLSChat.callKeyEnvelopeHandler
        let savedEpochHook = MLSChat.mlsEpochChangedHandler
        var previousEpochHookCalls = 0
        MLSChat.callKeyEnvelopeHandler = { _, _ in true }
        MLSChat.mlsEpochChangedHandler = { _, _ in previousEpochHookCalls += 1 }
        defer {
            MLSChat.callKeyEnvelopeHandler = savedEnvelopeHook
            MLSChat.mlsEpochChangedHandler = savedEpochHook
        }

        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let provider = MockCallKeyProvider()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)
        let probe = NXCallKeyEnvelope(groupId: "chat-1", callId: "call-1", epoch: 1)

        service.attach(api: makeAPI(), me: try makeUser(),
                       keyProvider: provider, transport: MockCallTransport())
        service.attach(api: makeAPI(), me: try makeUser(),
                       keyProvider: provider, transport: MockCallTransport())
        XCTAssertEqual(service.attachmentGeneration, 2)

        // РҐСѓРє РїСЂРёРЅР°РґР»РµР¶РёС‚ СЃРµСЂРІРёСЃСѓ (Р±РµР· СЃРµСЃСЃРёРё РѕС‚РІРµС‡Р°РµС‚ false), Р° РЅРµ РїСЂРµР¶РЅРµРјСѓ true.
        XCTAssertEqual(MLSChat.callKeyEnvelopeHandler?(Data([0x01]), probe), false,
                       "attach РѕР±СЏР·Р°РЅ Р·Р°РјРµРЅРёС‚СЊ MLSChat.callKeyEnvelopeHandler СЃРІРѕРёРј")
        XCTAssertNotNil(MLSChat.mlsEpochChangedHandler)

        await service.detach()

        XCTAssertEqual(MLSChat.callKeyEnvelopeHandler?(Data([0x01]), probe), true,
                       "detach РѕР±СЏР·Р°РЅ РІРµСЂРЅСѓС‚СЊ РїСЂРµР¶РЅРёР№ callKeyEnvelopeHandler")
        MLSChat.mlsEpochChangedHandler?("chat-1", 2)
        XCTAssertEqual(previousEpochHookCalls, 1,
                       "РґРІРѕР№РЅРѕР№ attach РЅРµ РґРѕР»Р¶РµРЅ СЃС‚Р°РІРёС‚СЊ РІР»РѕР¶РµРЅРЅС‹Рµ С…СѓРєРё")
    }

    // MARK: - РџРѕРєРѕР»РµРЅРёРµ РїРѕРґРєР»СЋС‡РµРЅРёСЏ: РёСЃС‚РѕСЂРёСЏ

    /// РћС‚РІРµС‚ РёСЃС‚РѕСЂРёРё СЃС‚Р°СЂРѕРіРѕ РїРѕРєРѕР»РµРЅРёСЏ РЅРµ РёРјРµРµС‚ РїСЂР°РІР° РїРѕРїР°СЃС‚СЊ РІ РЅРѕРІСѓСЋ СЃРµСЃСЃРёСЋ:
    /// generation token РѕС‚Р±СЂР°СЃС‹РІР°РµС‚ РµРіРѕ РїРѕСЃР»Рµ detach/attach.
    func testStaleHistoryResponseDoesNotLeakIntoNewSession() async throws {
        let staleTransport = MockCallTransport()
        staleTransport.historyResult = .success(try historyPage(ids: ["call-stale"]))
        staleTransport.historyDelayNanoseconds = 250_000_000
        let freshTransport = MockCallTransport()
        freshTransport.historyResult = .success(try historyPage(ids: ["call-fresh"]))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.attach(api: makeAPI(), me: try makeUser(), transport: staleTransport)
        let staleLoad = Task { @MainActor in
            await service.loadHistory()
        }
        await waitUntil { staleTransport.historyStarted }

        await service.detach()
        service.attach(api: makeAPI(), me: try makeUser(), transport: freshTransport)

        let staleResult = await staleLoad.value
        XCTAssertEqual(staleResult.map(\.id), ["call-stale"],
                       "caller РїРѕР»СѓС‡Р°РµС‚ СЃРІРѕР№ РѕС‚РІРµС‚ РєР°Рє РµСЃС‚СЊ")
        XCTAssertTrue(service.history.isEmpty,
                      "РёСЃС‚РѕСЂРёСЏ РїСЂРѕС€Р»РѕРіРѕ РїРѕРєРѕР»РµРЅРёСЏ РЅРµ РґРѕР»Р¶РЅР° РїРѕРїР°СЃС‚СЊ РІ РЅРѕРІСѓСЋ СЃРµСЃСЃРёСЋ")

        let freshResult = await service.loadHistory()
        XCTAssertEqual(freshResult.map(\.id), ["call-fresh"])
        XCTAssertEqual(service.history.map(\.id), ["call-fresh"])
    }

    // MARK: - E2EE: РіРµР№С‚ РЅРµ РѕР±С…РѕРґРёС‚СЃСЏ Р¶РёР·РЅРµРЅРЅС‹Рј С†РёРєР»РѕРј

    /// Р–РёР·РЅРµРЅРЅС‹Р№ С†РёРєР» РЅРµ РјРµРЅСЏРµС‚ E2EE-РєРѕРЅС‚СЂР°РєС‚: РїРѕСЃР»Рµ attach Рё СЃ РїРѕРґРєР»СЋС‡С‘РЅРЅС‹Рј
    /// РјРµРґРёР° С„Р°Р·Р° active РІСЃС‘ СЂР°РІРЅРѕ РЅРµРґРѕСЃС‚СѓРїРЅР°, РїРѕРєР° SDK РЅРµ РїРѕРґС‚РІРµСЂРґРёР» E2EE Рё
    /// СЃРѕР±РµСЃРµРґРЅРёРє РЅРµ РїРѕРґС‚РІРµСЂРґРёР» С‚Сѓ Р¶Рµ MLS-СЌРїРѕС…Сѓ С‡РµСЂРµР· NXEK-РєРѕРЅРІРµСЂС‚.
    func testAttachedLifecycleKeepsPeerConfirmedE2EEGateClosed() async throws {
        let transport = MockCallTransport()
        transport.createResult = .success(try decodeCall(
            callJSON(id: "call-e2ee", withLiveKit: true)))
        transport.fetchResult = .success(try decodeCall(
            callJSON(id: "call-e2ee", status: "active", withLiveKit: true)))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.attach(api: makeAPI(),
                       me: try makeUser(),
                       keyProvider: provider,
                       callKeySender: { bytes, chatID in
                           try await sender.send(bytes, chatID: chatID)
                       },
                       transport: transport)
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-e2ee" }

        let accepted = try decodeCall(callJSON(id: "call-e2ee", status: "active"))
        service.handleRealtimeEvent(type: "call.accept", call: accepted, fallbackChat: nil)
        await waitUntil { media.connectedCallID == "call-e2ee" }
        await waitUntil { sender.sent.count == 1 }

        XCTAssertEqual(service.phase, .connecting,
                       "Р°РєС‚РёРІРЅС‹Р№ Р·РІРѕРЅРѕРє РґРѕ РїРѕРґС‚РІРµСЂР¶РґС‘РЅРЅРѕРіРѕ E2EE вЂ” С„Р°Р»СЊС€РёРІС‹Р№ СѓСЃРїРµС…")
        XCTAssertFalse(service.session?.isE2EE ?? true,
                       "РєР»СЋС‡ РїРµСЂРµРґР°РЅ вЂ” СЌС‚Рѕ РµС‰С‘ РЅРµ E2EE")
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch)
        XCTAssertEqual(media.receivedE2EEKey?.count ?? 0, 32,
                       "MLS-РєР»СЋС‡ РѕР±СЏР·Р°РЅ РґРѕР№С‚Рё РґРѕ РјРµРґРёР°-РєР»РёРµРЅС‚Р°")

        // SDK РїРѕРґС‚РІРµСЂРґРёР» С€РёС„СЂРѕРІР°РЅРёРµ, РЅРѕ peer-РєРѕРЅРІРµСЂС‚Р° РµС‰С‘ РЅРµС‚: active Р·Р°РїСЂРµС‰С‘РЅ.
        media.confirmE2EE()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(service.phase, .connecting,
                       "SDK-РїРѕРґС‚РІРµСЂР¶РґРµРЅРёРµ Р±РµР· peer-РєРѕРЅРІРµСЂС‚Р° РЅРµ Р°РєС‚РёРІРёСЂСѓРµС‚ Р·РІРѕРЅРѕРє")
        XCTAssertFalse(service.session?.isE2EE ?? true)

        // РљРѕРЅРІРµСЂС‚ СЃРѕР±РµСЃРµРґРЅРёРєР° РґР»СЏ СѓСЃС‚Р°РЅРѕРІР»РµРЅРЅРѕР№ СЌРїРѕС…Рё вЂ” С‚РѕР»СЊРєРѕ С‚РµРїРµСЂСЊ active.
        XCTAssertTrue(deliverPeerEnvelope(service))
        await waitUntil { service.phase == .active }
        XCTAssertTrue(service.session?.isE2EE == true)
        XCTAssertEqual(service.confirmedPeerE2EEKeyEpoch, 1)
    }

    /// detach РІС‹С‡РёС‰Р°РµС‚ E2EE-РєРѕРЅС‚СЂР°РєС‚: РїРѕСЃР»Рµ РІС‹С…РѕРґР° Р·РІРѕРЅРѕРє РЅРµ РјРѕР¶РµС‚ СѓР№С‚Рё СЃ
    /// РїСЂРѕРІР°Р№РґРµСЂРѕРј/sender-РѕРј РїСЂРѕС€Р»РѕР№ СЃРµСЃСЃРёРё, Р° РЅРѕРІС‹Р№ Р·Р°РїСѓСЃРє Р±РµР· РїСЂРѕРІР°Р№РґРµСЂР°
    /// РѕР±СЏР·Р°РЅ РїСЂРѕРІР°Р»РёС‚СЊСЃСЏ fail-closed, Р° РЅРµ РїРѕРґРЅСЏС‚СЊ plaintext-РјРµРґРёР°.
    func testDetachLeavesNoE2EEKeySourceForNextCall() async throws {
        let transport = MockCallTransport()
        transport.createResult = .success(try decodeCall(
            callJSON(id: "call-plain", withLiveKit: true)))
        transport.fetchResult = .success(try decodeCall(
            callJSON(id: "call-plain", status: "active", withLiveKit: true)))
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-plain", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        let firstTransport = MockCallTransport()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.attach(api: makeAPI(),
                       me: try makeUser(),
                       keyProvider: provider,
                       callKeySender: { bytes, chatID in
                           try await sender.send(bytes, chatID: chatID)
                       },
                       transport: firstTransport)
        await service.detach()
        XCTAssertNil(service.testingKeyProvider)
        XCTAssertNil(service.testingCallKeySender)

        // РќРѕРІР°СЏ СЃРµСЃСЃРёСЏ Р±РµР· РїСЂРѕРІР°Р№РґРµСЂР°: РјРµРґРёР° РЅРµ РёРјРµРµС‚ РїСЂР°РІР° РїРѕРґРЅСЏС‚СЊСЃСЏ РІРѕРѕР±С‰Рµ.
        service.attach(api: makeAPI(), me: try makeUser(), transport: transport)
        XCTAssertNil(service.testingKeyProvider,
                     "attach Р±РµР· РїСЂРѕРІР°Р№РґРµСЂР° РѕР±СЏР·Р°РЅ РѕС‡РёС‰Р°С‚СЊ РїСЂРѕРІР°Р№РґРµСЂР° РїСЂРѕС€Р»РѕР№ СЃРµСЃСЃРёРё")
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-plain" }
        let accepted = try decodeCall(callJSON(id: "call-plain", status: "active"))
        service.handleRealtimeEvent(type: "call.accept", call: accepted, fallbackChat: nil)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-plain"] }
        XCTAssertNil(media.connectedCallID,
                     "Р±РµР· MLS-РєР»СЋС‡Р° РјРµРґРёР°РєР°РЅР°Р» РЅРµ РґРѕР»Р¶РµРЅ РїРѕРґРЅРёРјР°С‚СЊСЃСЏ")
        XCTAssertTrue(service.failure?.message.contains("E2EE") == true,
                      "РїСЂРёС‡РёРЅР° РѕР±СЏР·Р°РЅР° РЅР°Р·С‹РІР°С‚СЊ E2EE: \(service.failure?.message ?? "nil")")
    }
}
