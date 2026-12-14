//
//  CallTests.swift
//  NEXUSTests
//
//  Тесты клиентской части звонков: декодирование серверного контракта и
//  машина состояний общего ядра (ios/Nexus/CallsCore/NXCallService.swift).
//  Живого backend/LiveKit здесь нет и быть не может, поэтому проверяется ровно
//  то, что обещает клиент: без подтверждения сервера и без медиаканала
//  «успешного» звонка не появляется, причина показывается настоящая, а CallKit
//  получает connected только после медиа и подтверждённого E2EE.
//
//  Платформенные реализации заменены общими протоколами из
//  ios/Nexus/CallsCore/NXCallPlatform.swift: NXCallMediaClient (медиа, явный
//  callID), NXCallPlatformNotifications (системный экран) и
//  NXCallPlatformAudio (аудиосессия и маршрут). Системный экран и живой
//  аудиосеанс проверяются на устройстве (см. ios/CALLS.md), а здесь — порядок
//  вызовов и отсутствие фальшивого «звонок идёт».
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
                          ringExpiresAt: String = "2099-01-01T00:00:00Z",
                          extra: String = "") -> String {
        let reason = endReason.map { "\"\($0)\"" } ?? "null"
        let livekit = withLiveKit
            ? #", "livekit":{"url":"wss:\/\/sfu.example\/livekit","token":"token-device","room":"\#(id)","identity":"device-1","expires_at":"2026-12-12T12:10:00Z"}"#
            : ""
        return """
        {"call_id":"\(id)","chat_id":"\(chatID)","initiator_id":"\(initiator)",
         "kind":"\(kind)","status":"\(status)","started_at":"2026-12-12T12:00:00Z",
         "answered_at":null,"ended_at":null,"end_reason":\(reason),
         "ring_expires_at":"\(ringExpiresAt)","peer":null\(livekit)\(extra)}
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

    private func waitUntil(_ timeout: TimeInterval = 8,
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

    // MARK: - Медиа-клиент-запись

    /// Медиа-клиент, который ничего не изображает, но записывает, с каким
    /// callID/ключом его попросили подключиться и какие команды пришли: так
    /// проверяется проводка общего контракта NXCallMediaClient (явный callID,
    /// E2EE-ключ сырыми байтами), mute и CallKit без живого LiveKit.
    @MainActor
    private final class RecordingMediaClient: NXCallMediaClient {
        var onStateChange: (@MainActor (NXCallMediaState) -> Void)?
        var onRemoteVideoChanged: (@MainActor () -> Void)?
        var onLocalVideoChanged: (@MainActor () -> Void)?
        var onE2EEStateChange: (@MainActor (NXCallE2EEState) -> Void)?
        var isE2EEActive = false

        private(set) var connectedURL: URL?
        private(set) var receivedCallID: String?
        private(set) var receivedE2EEKey: Data?
        private(set) var updateE2EEKeyCalls: [Data] = []
        private(set) var disconnectCount = 0
        private(set) var micChanges: [Bool] = []
        /// Ошибка, которой SDK «не принял» новый ключ при ротации.
        var updateE2EEKeyError: Error?

        func connect(url: URL, token: String, videoEnabled: Bool, callID: String,
                     e2eeKey: Data?) async throws {
            connectedURL = url
            receivedCallID = callID
            receivedE2EEKey = e2eeKey
            onStateChange?(.connecting)
            onStateChange?(.connected)
        }

        func disconnect() async { disconnectCount += 1 }
        func setMicrophone(enabled: Bool) async throws { micChanges.append(enabled) }
        func setCamera(enabled: Bool) async throws {}
        func flipCamera() async throws {}

        /// Ротация E2EE-ключа на живом звонке: записываем новый материал и не
        /// пересоздаём клиент. `isE2EEActive` SDK в тесте остаётся true (как у
        /// реального frame cryptor после setKey), поэтому гейт после ротации
        /// требует только новый peer-конверт.
        func updateE2EEKey(_ key: Data) async throws {
            if let updateE2EEKeyError { throw updateE2EEKeyError }
            updateE2EEKeyCalls.append(key)
            receivedE2EEKey = key
        }

        var hasRemoteVideo: Bool { false }
        var hasLocalVideo: Bool { false }

        /// Эмулирует подтверждение E2EE самим SDK (E2EEState.ok).
        func confirmE2EE() {
            isE2EEActive = true
            onE2EEStateChange?(.active)
        }

        /// Эмулирует отказ E2EE от SDK (missing_key/encryption_failed/…).
        func failE2EE(_ reason: String = "decryption_failed") {
            isE2EEActive = false
            onE2EEStateChange?(.failed(reason))
        }
    }

    // MARK: - E2EE-провайдер и транспорт конвертов (mock)

    /// Полный mock протокольного E2EE-провайдера: экспорт ключа, сборка
    /// NXEK-конверта, проверка конверта собеседника и retire. Тесты гоняют
    /// сервис по настоящему контракту NXCallE2EEKeyProviding, а не по
    /// легаси-замыканию (у легаси нет эпохи/envelope, и handshake с ним
    /// обязан проваливаться fail-closed).
    @MainActor
    private final class MockCallKeyProvider: NXCallE2EEKeyProviding {
        var key = Data(repeating: 7, count: 32)
        var epoch: UInt64 = 1
        /// epoch, которую «выведет» проверка конверта; nil = текущая epoch.
        var acceptEpoch: UInt64?
        var exportError: Error?
        var envelopeError: Error?
        var acceptError: Error?

        private(set) var exportedEpochs: [UInt64?] = []
        private(set) var envelopeBuilds: [(groupId: String, callId: String,
                                           expectedEpoch: UInt64?)] = []
        private(set) var acceptedEnvelopeCount = 0
        private(set) var retireCallIDs: [String] = []

        func exportCallKeyMaterial(groupId: String, callId: String,
                                   expectedEpoch: UInt64?) throws -> NXCallKeyMaterial {
            if let exportError { throw exportError }
            exportedEpochs.append(expectedEpoch)
            return NXCallKeyMaterial(rawKey: [UInt8](key), epoch: epoch, callId: callId)
        }

        func callKeyEnvelope(groupId: String, callId: String,
                             expectedEpoch: UInt64?) throws -> Data {
            if let envelopeError { throw envelopeError }
            envelopeBuilds.append((groupId, callId, expectedEpoch))
            return CallTests.makeEnvelopeBytes(groupId: groupId,
                                               callId: callId,
                                               epoch: expectedEpoch ?? epoch)
        }

        func acceptCallKeyEnvelope(groupId: String, callId: String,
                                   envelope: Data) throws -> NXCallKeyMaterial {
            if let acceptError { throw acceptError }
            acceptedEnvelopeCount += 1
            return NXCallKeyMaterial(rawKey: [UInt8](key),
                                     epoch: acceptEpoch ?? epoch,
                                     callId: callId)
        }

        func retireCallKey(callId: String) {
            retireCallIDs.append(callId)
        }
    }

    /// Записывающий callKeySender: фиксирует, какие байты и в какой чат ушли.
    /// Ошибка sender-а эмулирует «MLS-сообщение не отправилось».
    @MainActor
    private final class RecordingCallKeySender {
        private(set) var sent: [(bytes: Data, chatID: String)] = []
        var error: Error?
        /// Дополнительное действие после успешной отправки (например,
        /// эмуляция немедленного ответа собеседника).
        var onSend: ((Data, String) -> Void)?

        func send(_ bytes: Data, chatID: String) async throws {
            if let error { throw error }
            sent.append((bytes, chatID))
            onSend?(bytes, chatID)
        }
    }

    /// Минимальный v1 NXEK-wire (docs/calls/E2EE.md §4.1): header
    /// magic/version/kind, epoch big-endian, u16-длины id, сами id и 96 байт
    /// roster/key/confirmation. Криптографию здесь не проверяем — для тестов
    /// важны call/group/epoch, которые маршрутизирует сервис; содержимое
    /// конверта проверяет mock-провайдер.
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

    /// Доставляет «конверт собеседника» для установленной эпохи через
    /// настоящий entry point сервиса (handleCallKeyPayload), не подменяя гейт.
    @discardableResult
    private func deliverPeerEnvelope(_ service: NXCallService,
                                     callID: String? = nil,
                                     chatID: String? = nil,
                                     epoch: UInt64? = nil) -> Bool {
        guard let resolvedCallID = callID ?? service.session?.callID,
              let resolvedChatID = chatID ?? service.session?.chatID,
              !resolvedCallID.isEmpty, !resolvedChatID.isEmpty else { return false }
        let resolvedEpoch = epoch ?? service.installedE2EEKeyEpoch
        let bytes = Self.makeEnvelopeBytes(groupId: resolvedChatID,
                                           callId: resolvedCallID,
                                           epoch: resolvedEpoch)
        guard let envelope = CryptoBridge.parseCallKeyEnvelope(bytes) else { return false }
        return service.handleCallKeyPayload(bytes, envelope: envelope)
    }

    /// Собирает сервис как iOS-приложение: протокольный провайдер (mock) и
    /// sender конвертов идут в init. Легаси-замыкание включается только явно.
    private func makeService(_ transport: MockCallTransport,
                             media: (any NXCallMediaClient)? = nil,
                             callKit: RecordingCallKit? = nil,
                             audio: RecordingAudioSession? = nil,
                             keyProvider: MockCallKeyProvider? = nil,
                             callKeySender: NXCallKeyEnvelopeSender? = nil,
                             legacyKeyProvider: NXCallE2EEKeyProvider? = nil,
                             e2eeConfirmationTimeout: TimeInterval = 8,
                             earlyEnvelopeTTL: TimeInterval = 15,
                             audioActivationTimeout: TimeInterval = 3,
                             handshakeResendInterval: TimeInterval = 2) -> NXCallService {
        // Без явной CallKit-заглушки считаем, что системного экрана нет:
        // тест не должен зависеть от реального CallKit в тестовом хосте и от
        // того, распознан ли XCTest. Аудиосессию тогда активируем вручную.
        let resolvedCallKit: RecordingCallKit
        if let callKit {
            resolvedCallKit = callKit
        } else {
            let unavailable = RecordingCallKit()
            unavailable.reportsAvailable = false
            resolvedCallKit = unavailable
        }
        // Протокольный провайдер — основной путь. Легаси-замыкание несовместимо
        // с peer-confirmed handshake, поэтому включается только при явной
        // передаче legacyKeyProvider (тест fail-closed легаси-пути).
        let resolvedKeyProvider: (any NXCallE2EEKeyProviding)?
        if legacyKeyProvider != nil {
            resolvedKeyProvider = nil
        } else {
            resolvedKeyProvider = keyProvider ?? MockCallKeyProvider()
        }
        // Сервис собирается ровно так же, как iOS-приложение: через
        // NXCallPlatform. Фабрика медиа получает callID (общий контракт), а
        // заглушка без SDK остаётся честной заглушкой.
        let platform = NXCallPlatform(
            mediaFactory: { _ -> any NXCallMediaClient in
                if let media { return media }
                return NXUnavailableLiveKitClient()
            },
            audio: audio ?? RecordingAudioSession(),
            notifications: resolvedCallKit,
            haptics: NXCallPlatformHapticsNoop())
        return NXCallService(transport: transport,
                             platform: platform,
                             e2eeKeyProvider: legacyKeyProvider,
                             keyProvider: resolvedKeyProvider,
                         callKeySender: callKeySender,
                         e2eeConfirmationTimeout: e2eeConfirmationTimeout,
                         earlyCallKeyEnvelopeTTL: earlyEnvelopeTTL,
                         audioActivationTimeout: audioActivationTimeout,
                         handshakeResendInterval: handshakeResendInterval)
    }

    // MARK: - CallKit-заглушка

    /// Системный экран-заглушка по общему контракту
    /// NXCallPlatformNotifications. Push/foreground-наблюдатель здесь не нужны:
    /// у протокола есть default no-op реализации, а тесты не вызывают attach.
    @MainActor
    private final class RecordingCallKit: NXCallPlatformNotifications {
        var incomingReports: [(callID: String, peerName: String, hasVideo: Bool)] = []
        var updateReports: [(callID: String, peerName: String, hasVideo: Bool?)] = []
        var outgoingReports: [(callID: String, peerName: String, hasVideo: Bool)] = []
        var connectedReports: [String] = []
        var endedReports: [(callID: String, reason: NXCallEndReason)] = []
        var requestedAnswers: [String] = []
        var muteSyncs: [(callID: String, muted: Bool)] = []
        var resetCount = 0
        /// Фоновое время входящего звонка: платформа обязана отпустить его на
        /// любом терминальном переходе, иначе приложение останется в фоне.
        var beginBackgroundTaskCount = 0
        var endBackgroundTaskCount = 0
        /// false — эмуляция «системного экрана нет» (нет права/симулятор).
        var reportsAvailable = true

        func reportIncoming(callID: String, peerName: String, hasVideo: Bool) -> Bool {
            incomingReports.append((callID, peerName, hasVideo))
            return reportsAvailable
        }

        func updateIncoming(callID: String, peerName: String, hasVideo: Bool?) {
            updateReports.append((callID, peerName, hasVideo))
        }

        func reportOutgoing(callID: String, peerName: String, hasVideo: Bool) -> Bool {
            outgoingReports.append((callID, peerName, hasVideo))
            return reportsAvailable
        }

        func reportConnected(callID: String) { connectedReports.append(callID) }
        func reportEnded(callID: String, reason: NXCallEndReason) {
            endedReports.append((callID, reason))
        }
        func requestAnswer(callID: String) { requestedAnswers.append(callID) }
        func syncMuted(callID: String, muted: Bool) { muteSyncs.append((callID, muted)) }
        func reset() { resetCount += 1 }

        func beginRingingBackgroundTask() { beginBackgroundTaskCount += 1 }
        func endRingingBackgroundTask() { endBackgroundTaskCount += 1 }

        var lastEndReason: NXCallEndReason? {
            guard let last = endedReports.last else { return nil }
            return last.reason
        }

        var firstOutgoingHasVideo: Bool? {
            guard let first = outgoingReports.first else { return nil }
            return first.hasVideo
        }

        var firstMuteSyncMuted: Bool? {
            guard let first = muteSyncs.first else { return nil }
            return first.muted
        }

        var lastMuteSyncMuted: Bool? {
            guard let last = muteSyncs.last else { return nil }
            return last.muted
        }
    }

    // MARK: - Аудиосессия-заглушка

    /// Аудиосессия-заглушка по общему контракту NXCallPlatformAudio.
    /// `callKitDidActivate/Deactivate` — не требования протокола, а iOS-хуки
    /// CallKit-окна: тест эмулирует provider(_:didActivate:) и проверяет, что
    /// сервис разрешает/гасит медиа только внутри этого окна.
    @MainActor
    private final class RecordingAudioSession: NXCallPlatformAudio {
        var isCallKitAudioActive = false
        var currentRoute: NXCallAudioRoute = .receiver
        var onRouteChange: (@MainActor (NXCallAudioRoute) -> Void)?
        var onInterruption: (@MainActor (NXCallAudioInterruption) -> Void)?

        private(set) var preparedVideos: [Bool] = []
        private(set) var activationAttempts = 0
        private(set) var deactivationCount = 0
        private(set) var speakerChanges: [Bool] = []
        private(set) var manuallyActivated = false
        var activationError: Error?

        var isMediaAudioReady: Bool { isCallKitAudioActive || manuallyActivated }

        func prepareForCall(isVideo: Bool) { preparedVideos.append(isVideo) }

        func callKitDidActivate(isVideo: Bool) {
            isCallKitAudioActive = true
            manuallyActivated = false
        }

        func callKitDidDeactivate() {
            isCallKitAudioActive = false
            manuallyActivated = false
        }

        func activateForMedia(isVideo: Bool) throws {
            if let activationError { throw activationError }
            activationAttempts += 1
            manuallyActivated = true
            currentRoute = isVideo ? .speaker : .receiver
        }

        func deactivateForMedia() {
            deactivationCount += 1
            manuallyActivated = false
            isCallKitAudioActive = false
        }

        func refreshRoute() -> NXCallAudioRoute { currentRoute }

        func setSpeaker(enabled: Bool) throws -> NXCallAudioRoute {
            speakerChanges.append(enabled)
            if enabled {
                currentRoute = .speaker
            } else if currentRoute == .speaker {
                currentRoute = .receiver
            }
            return currentRoute
        }

        /// Окно CallKit открылось (provider(_:didActivate:)).
        func simulateCallKitActivation(isVideo: Bool, service: NXCallService) {
            callKitDidActivate(isVideo: isVideo)
            service.systemAudioActivated()
        }
    }

    // MARK: - Сборка сервиса

    /// Доводит исходящий звонок до состояния «сервер принял, медиа
    /// подключилось, E2EE ещё не подтверждён» и возвращает его.
    private func startOutgoingToConnecting(_ service: NXCallService,
                                           transport: MockCallTransport,
                                           callKit: RecordingCallKit?,
                                           audio: RecordingAudioSession,
                                           media: RecordingMediaClient,
                                           callID: String = "call-1",
                                           kind: APICallKind = .audio) async throws {
        transport.createResult = .success(try decodeCall(
            callJSON(id: callID, kind: kind.rawValue, withLiveKit: true)))
        transport.fetchResult = .success(try decodeCall(
            callJSON(id: callID, kind: kind.rawValue, status: "active", withLiveKit: true)))
        service.startCall(chat: try makeChat(), kind: kind)
        await waitUntil { service.session?.callID == callID }
        if callKit != nil {
            XCTAssertEqual(callKit?.outgoingReports.count ?? 0, 1,
                           "исходящий звонок обязан появиться на системном экране")
            // CXStartCallAction fulfilled → система открыла окно аудиосессии.
            audio.simulateCallKitActivation(isVideo: kind == .video, service: service)
        }
        let accepted = try decodeCall(callJSON(id: callID, kind: kind.rawValue, status: "active"))
        service.handleRealtimeEvent(type: "call.accept", call: accepted, fallbackChat: nil)
        await waitUntil { media.connectedURL != nil }
    }

    /// Доводит E2EE-handshake до конца: проверяет, что без подтверждения
    /// собеседника фаза активной не становится, доставляет peer-конверт,
    /// подтверждает E2EE от SDK и ждёт active. Именно так ведёт себя
    /// продакшн-путь; тесты не обходят гейт ни в одном месте.
    private func confirmE2EEAndWaitActive(_ service: NXCallService,
                                          media: RecordingMediaClient) async {
        XCTAssertEqual(service.phase, .connecting,
                       "active до подтверждения E2EE — фальшивый успех")
        deliverPeerEnvelope(service)
        media.confirmE2EE()
        await waitUntil { service.phase == .active }
        XCTAssertTrue(service.session?.isE2EE == true,
                      "active без подтверждённого peer+SDK — фальшивый E2EE")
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

    /// Заглушка без LiveKit проверяется через ОБЩИЙ контракт
    /// NXCallMediaClient: сервис получает медиа именно как этот протокол,
    /// поэтому важно, что conformance принимает callID и ротацию ключа.
    func testUnavailableLiveKitClientThrowsRealReason() async {
        let client: any NXCallMediaClient = NXUnavailableLiveKitClient()
        XCTAssertFalse(client.hasRemoteVideo)
        do {
            try await client.connect(url: URL(string: "wss://sfu.example")!,
                                     token: "x",
                                     videoEnabled: true,
                                     callID: "call-1",
                                     e2eeKey: Data(repeating: 1, count: 32))
            XCTFail("connect без LiveKit не должен проходить успешно")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("LiveKit Swift SDK не подключён"),
                          "причина должна объяснять отсутствие SDK: \(error.localizedDescription)")
        }
        do {
            try await client.updateE2EEKey(Data(repeating: 2, count: 32))
            XCTFail("ротация E2EE-ключа без LiveKit не должна проходить успешно")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("LiveKit Swift SDK не подключён"),
                          "ротация без SDK обязана честно назвать причину: \(error.localizedDescription)")
        }
    }

    // MARK: - LiveKit SDK и E2EE

    /// Пин SDK проверяется не только в ios/project.yml: если XcodeGen или
    /// резолв пакета молча потеряет LiveKit, canImport(LiveKit) выключится,
    /// сборка платформы подставит заглушку — и звонки будут «тихо» падать без
    /// медиа. Этот тест падает первым.
    func testLiveKitSDKIsLinkedIntoTheIOSBuild() {
        XCTAssertTrue(NXLiveKitClientFactory.isLinked,
                      "LiveKit SDK не влинкован: canImport(LiveKit) == false, ios/project.yml не применился")
        XCTAssertEqual(NXLiveKitClientFactory.linkedSDKVersion, "2.21.0",
                       "обновите точный пин в ios/project.yml и константу в этом тесте вместе")
    }

    /// Ключ E2EE и явный callID из слоя звонка доходят до медиа-клиента, но в
    /// состояние звонка (а значит и в UI) E2EE попадает только после
    /// E2EEState.ok от SDK. Фаза active до подтверждения недопустима.
    func testE2EEKeyIsPassedToMediaClientAndNotToUIState() async throws {
        let transport = MockCallTransport()
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: "call-e2ee", status: "active", withLiveKit: true)))
        let media = RecordingMediaClient()
        let key = Data((0..<32).map { UInt8($0) })
        let provider = MockCallKeyProvider()
        provider.key = key
        let service = makeService(transport, media: media, keyProvider: provider)

        service.handleRealtimeEvent(type: "call.invite",
                                    call: try decodeCall(callJSON(id: "call-e2ee")),
                                    fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)
        service.acceptIncoming()

        await waitUntil { media.connectedURL != nil }
        XCTAssertEqual(media.receivedCallID, "call-e2ee",
                       "callID обязан доходить до медиа-клиента явным параметром")
        XCTAssertEqual(media.receivedE2EEKey, key,
                       "общий ключ обязан дойти до медиа-клиента")
        XCTAssertFalse(service.session?.isE2EE ?? true,
                       "до подтверждения SDK UI не должен показывать E2EE")
        await confirmE2EEAndWaitActive(service, media: media)
    }

    /// Fail closed: без MLS-производного ключа медиа не поднимается вовсе,
    /// а звонок завершается на сервере с честной причиной.
    func testMissingE2EEKeyFailsClosedAndNeverConnects() async throws {
        let transport = MockCallTransport()
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: "call-plain", status: "active", withLiveKit: true)))
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-plain", status: "ended", endReason: "hangup")))
        let media = RecordingMediaClient()
        let audio = RecordingAudioSession()
        let callKit = RecordingCallKit()
        let service = makeService(transport,
                                  media: media,
                                  callKit: callKit,
                                  audio: audio,
                                  legacyKeyProvider: { _ in nil })

        service.handleRealtimeEvent(type: "call.invite",
                                    call: try decodeCall(callJSON(id: "call-plain")),
                                    fallbackChat: nil)
        service.acceptIncoming()
        XCTAssertEqual(callKit.requestedAnswers, ["call-plain"],
                       "ответ обязан идти через CXAnswerCallAction")
        audio.simulateCallKitActivation(isVideo: false, service: service)
        service.systemAnswer(callID: "call-plain")

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-plain"] }
        XCTAssertNil(media.connectedURL, "без ключа медиаканал не должен подниматься")
        XCTAssertTrue(service.failure?.message.contains("E2EE") == true,
                      "причина должна называть E2EE: \(service.failure?.message ?? "nil")")
        XCTAssertTrue(callKit.connectedReports.isEmpty)
        XCTAssertEqual(callKit.lastEndReason, NXCallEndReason.failed,
                       "CallKit обязан узнать о провале звонка")
    }

    /// SDK прямо сказал, что шифрование не работает: продолжать разговор
    /// нельзя, даже если RTP-пакеты ходят.
    func testE2EEFailureFromSDKEndsCall() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)
        media.failE2EE()

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        XCTAssertTrue(service.failure?.message.contains("E2EE") == true)
        XCTAssertTrue(callKit.connectedReports.isEmpty,
                      "connected не должен уйти до подтверждённого E2EE")
        XCTAssertEqual(callKit.lastEndReason, NXCallEndReason.failed)
    }

    /// SDK не подтвердил E2EE за отведённое время: звонок не выдаётся за
    /// успешный и завершается на сервере.
    func testE2EEConfirmationTimeoutFailsCall() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport,
                                  media: media,
                                  callKit: callKit,
                                  audio: audio,
                                  e2eeConfirmationTimeout: 0.8)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        XCTAssertTrue(service.failure?.message.contains("E2EE") == true,
                      "причина должна называть E2EE: \(service.failure?.message ?? "nil")")
        XCTAssertTrue(callKit.connectedReports.isEmpty)
    }

    // MARK: - E2EE lifecycle: peer-confirmed гейт, конверты, ротация

    /// Входящий звонок до «сервер принял + медиа подключено» (E2EE ещё не
    /// подтверждён). Системного экрана нет — accept идёт напрямую.
    private func startIncomingToConnecting(_ service: NXCallService,
                                           transport: MockCallTransport,
                                           media: RecordingMediaClient,
                                           callID: String = "call-in",
                                           chatID: String = "chat-1") async throws {
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: callID, chatID: chatID, status: "active", withLiveKit: true)))
        service.handleRealtimeEvent(
            type: "call.invite",
            call: try decodeCall(callJSON(id: callID, chatID: chatID)),
            fallbackChat: nil)
        service.acceptIncoming()
        await waitUntil { media.connectedURL != nil }
    }

    /// Конверт уходит в MLS-группу чата ровно один раз после экспорта ключа;
    /// до peer-подтверждения и E2EEState.ok звонок остаётся connecting.
    func testEnvelopeIsSentOnceAndGateStaysClosed() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  callKeySender: { try await sender.send($0, chatID: $1) })
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)

        await waitUntil { sender.sent.count == 1 }
        XCTAssertEqual(service.sentCallKeyEnvelopeCount, 1,
                       "конверт ключа обязан уйти ровно один раз на эпоху")
        XCTAssertEqual(sender.sent.first?.chatID, "chat-1",
                       "конверт уходит в MLS-группу чата, не в REST/WS")
        let header = try XCTUnwrap(sender.sent.first.flatMap {
            CryptoBridge.parseCallKeyEnvelope($0.bytes)
        })
        XCTAssertEqual(header.callId, "call-1")
        XCTAssertEqual(header.groupId, "chat-1")
        XCTAssertEqual(header.epoch, 1)

        // Ключ установлен и медиа подключено, но подтверждений ещё нет.
        XCTAssertEqual(service.phase, .connecting)
        XCTAssertFalse(service.session?.isE2EE ?? true)
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch)
        media.confirmE2EE()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(service.phase, .connecting,
                       "SDK-подтверждение без peer-подтверждения не активирует звонок")
        XCTAssertFalse(service.session?.isE2EE ?? true)

        deliverPeerEnvelope(service)
        await waitUntil { service.phase == .active }
        XCTAssertEqual(service.confirmedPeerE2EEKeyEpoch, 1)
        XCTAssertTrue(service.session?.isE2EE == true)
    }

    /// Гейт обратной стороны: peer-конверт проверен, но SDK E2EE не
    /// подтвердил — active по-прежнему запрещён.
    func testGateBlocksActiveUntilSDKConfirmsE2EE() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)

        deliverPeerEnvelope(service)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(service.phase, .connecting,
                       "peer-конверт без E2EEState.ok не делает звонок активным")
        XCTAssertEqual(service.confirmedPeerE2EEKeyEpoch, 1)
        XCTAssertFalse(service.session?.isE2EE ?? true)

        media.confirmE2EE()
        await waitUntil { service.phase == .active }
        XCTAssertTrue(service.session?.isE2EE == true)
    }

    /// Handshake-таймаут: не подтвердили ни собеседник, ни SDK. Терминальный
    /// провал с явной причиной, серверный конец, retire; plaintext-фолбэка нет.
    func testHandshakeTimeoutFailsClosedAndRetiresKey() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let callKit = RecordingCallKit()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio,
                                  keyProvider: provider,
                                  e2eeConfirmationTimeout: 0.8)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        XCTAssertTrue(service.failure?.message.contains("E2EE handshake timeout") == true,
                      "причина обязана называть handshake timeout: \(service.failure?.message ?? "nil")")
        XCTAssertFalse(service.session?.isE2EE ?? true)
        XCTAssertEqual(provider.retireCallIDs, ["call-1"],
                       "на терминальном провале ключ звонка обязан быть ретирован")
        XCTAssertTrue(callKit.connectedReports.isEmpty,
                      "CallKit не должен получить connected без подтверждённого E2EE")
    }

    /// Дубликат peer-конверта (at-least-once доставка MLS) идемпотентен:
    /// проверяется повторно, но не рвёт активный звонок и не сбрасывает гейт.
    func testDuplicatePeerEnvelopeIsIdempotent() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)

        media.confirmE2EE()
        XCTAssertTrue(deliverPeerEnvelope(service))
        await waitUntil { service.phase == .active }
        XCTAssertTrue(deliverPeerEnvelope(service),
                      "повторный конверт — служебный NXEK, consumed")
        XCTAssertEqual(provider.acceptedEnvelopeCount, 2,
                       "повтор проверяется провайдером, а не принимается вслепую")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(service.phase, .active)
        XCTAssertTrue(service.session?.isE2EE == true)
        XCTAssertNil(service.failure)
        XCTAssertEqual(provider.retireCallIDs, [])
    }

    /// Конверт, пришедший до старта сессии, буферизуется (bounded TTL) и
    /// дренируется на старте медиа: звонок не теряет подтверждение из-за
    /// порядка message.new / call.invite.
    func testEarlyPeerEnvelopeIsQueuedAndDrainedOnSessionStart() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)

        // Сессии ещё нет: конверт приходит «в пустоту» и не должен потеряться.
        let earlyBytes = Self.makeEnvelopeBytes(groupId: "chat-1",
                                                callId: "call-in", epoch: 1)
        let earlyHeader = try XCTUnwrap(CryptoBridge.parseCallKeyEnvelope(earlyBytes))
        XCTAssertTrue(service.handleCallKeyPayload(earlyBytes, envelope: earlyHeader))
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch,
                     "без сессии конверт нельзя применять")

        try await startIncomingToConnecting(service, transport: transport,
                                            media: media, callID: "call-in")
        await waitUntil { service.confirmedPeerE2EEKeyEpoch == 1 }
        media.confirmE2EE()
        await waitUntil { service.phase == .active }
        XCTAssertTrue(service.session?.isE2EE == true)
    }

    /// Чужой call_id и чужая MLS-группа гейт не подтверждают. Это всё равно
    /// служебный NXEK (consumed, не история чата), но звонок не рвётся.
    func testWrongCallAndGroupEnvelopesAreRejected() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        media.confirmE2EE()

        let wrongCall = Self.makeEnvelopeBytes(groupId: "chat-1",
                                               callId: "call-other", epoch: 1)
        XCTAssertTrue(service.handleCallKeyPayload(
            wrongCall, envelope: try XCTUnwrap(CryptoBridge.parseCallKeyEnvelope(wrongCall))))
        let wrongGroup = Self.makeEnvelopeBytes(groupId: "chat-other",
                                                callId: "call-1", epoch: 1)
        XCTAssertTrue(service.handleCallKeyPayload(
            wrongGroup, envelope: try XCTUnwrap(CryptoBridge.parseCallKeyEnvelope(wrongGroup))))
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch,
                     "чужой конверт не подтверждает текущий звонок")
        XCTAssertEqual(service.phase, .connecting)

        // Настоящий конверт после мусора всё равно подтверждает и активирует.
        deliverPeerEnvelope(service)
        await waitUntil { service.phase == .active }
    }

    /// Stale-эпоха отклоняется молча (конверт consumed), а правильная эпоха
    /// подтверждает звонок: старый ключ не может «подтвердить» новый.
    func testStaleEpochEnvelopeIsRejected() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        provider.epoch = 2
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        XCTAssertEqual(service.installedE2EEKeyEpoch, 2)
        media.confirmE2EE()

        let stale = Self.makeEnvelopeBytes(groupId: "chat-1",
                                           callId: "call-1", epoch: 1)
        XCTAssertTrue(service.handleCallKeyPayload(
            stale, envelope: try XCTUnwrap(CryptoBridge.parseCallKeyEnvelope(stale))))
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch,
                     "stale epoch не подтверждает установленный ключ")
        XCTAssertEqual(service.phase, .connecting)

        deliverPeerEnvelope(service) // epoch = installed = 2
        await waitUntil { service.phase == .active }
        XCTAssertEqual(service.confirmedPeerE2EEKeyEpoch, 2)
    }

    /// Провайдер вывел ключ другой эпохи: это рассинхронизация MLS, и звонок
    /// завершается fail-closed, а не продолжается на несовпавшем ключе.
    func testAcceptEpochMismatchFailsClosed() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        provider.acceptEpoch = 9
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  e2eeConfirmationTimeout: 0.8)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        deliverPeerEnvelope(service)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        XCTAssertTrue(service.failure?.message.contains("E2EE") == true)
        XCTAssertFalse(service.session?.isE2EE ?? true)
        XCTAssertTrue(provider.retireCallIDs.contains("call-1"))
    }

    /// Ротация: MLS-эпоха выросла → новый ключ уходит в живой медиа-SDK, новый
    /// конверт отправлен, E2EE снова активно только после peer+SDK.
    func testEpochRotationUpdatesMediaKeyAndReconfirms() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  callKeySender: { try await sender.send($0, chatID: $1) })
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)
        XCTAssertEqual(service.installedE2EEKeyEpoch, 1)

        let newKey = Data(repeating: 8, count: 32)
        provider.key = newKey
        provider.epoch = 2
        service.handleMLSEpochChanged(chatId: "chat-1", epoch: 2)

        await waitUntil { media.updateE2EEKeyCalls.count == 1 }
        XCTAssertEqual(media.updateE2EEKeyCalls.first, newKey,
                       "новый ключ обязан уйти в живой медиа-SDK")
        XCTAssertEqual(service.installedE2EEKeyEpoch, 2)
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch,
                     "новая эпоха требует нового подтверждения собеседника")
        XCTAssertFalse(service.session?.isE2EE ?? true,
                       "после ротации E2EE не активно, пока peer не подтвердил")
        await waitUntil { sender.sent.count == 2 }
        let lastHeader = try XCTUnwrap(sender.sent.last.flatMap {
            CryptoBridge.parseCallKeyEnvelope($0.bytes)
        })
        XCTAssertEqual(lastHeader.epoch, 2)

        deliverPeerEnvelope(service, epoch: 2)
        await waitUntil { service.session?.isE2EE == true }
        XCTAssertEqual(service.confirmedPeerE2EEKeyEpoch, 2)
        XCTAssertEqual(service.phase, .active, "ротация не рвёт идущий звонок")
        XCTAssertEqual(provider.retireCallIDs, [])
    }

    /// SDK не умеет/не принял ротацию ключа: продолжать на старом ключе
    /// запрещено — терминальный провал с серверным концом и retire.
    func testRotationFailureEndsCallWithoutStaleKey() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        media.updateE2EEKeyError = NXCallMediaCapabilityError.unsupported("ротацию ключа")
        provider.epoch = 2
        service.handleMLSEpochChanged(chatId: "chat-1", epoch: 2)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        XCTAssertTrue(service.failure?.message.contains("E2EE") == true)
        XCTAssertFalse(service.session?.isE2EE ?? true)
        XCTAssertTrue(provider.retireCallIDs.contains("call-1"))
        await waitUntil { media.disconnectCount >= 1 }
    }

    /// Собеседник не подтвердил новую эпоху: bounded ожидание и fail-closed,
    /// а не тихое продолжение на неподтверждённом ключе.
    func testRotationTimeoutFailsCall() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  callKeySender: { try await sender.send($0, chatID: $1) },
                                  e2eeConfirmationTimeout: 0.8)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        provider.epoch = 2
        service.handleMLSEpochChanged(chatId: "chat-1", epoch: 2)
        await waitUntil { service.installedE2EEKeyEpoch == 2 }

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        XCTAssertTrue(service.failure?.message.contains("E2EE rotation") == true,
                      "причина обязана называть rotation: \(service.failure?.message ?? "nil")")
        XCTAssertFalse(service.session?.isE2EE ?? true)
        XCTAssertTrue(provider.retireCallIDs.contains("call-1"))
    }

    /// Конверт не отправился (MLS-сообщение упало): handshake невозможен,
    /// звонок завершается fail-closed.
    func testEnvelopeSenderFailureEndsCall() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        sender.error = NXCallMediaCapabilityError.unsupported("отправку конверта")
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  callKeySender: { try await sender.send($0, chatID: $1) })
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        XCTAssertTrue(service.failure?.message.contains("E2EE") == true)
        XCTAssertEqual(provider.retireCallIDs, ["call-1"])
        XCTAssertFalse(service.session?.isE2EE ?? true)
    }

    /// Легаси-замыкание не умеет envelope/epoch: оно не может пройти
    /// peer-confirmed гейт и притвориться E2EE — только fail-closed таймаут.
    func testLegacyKeyProviderCannotPassPeerGate() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  legacyKeyProvider: { _ in Data(repeating: 9, count: 32) },
                                  e2eeConfirmationTimeout: 0.8)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        media.confirmE2EE()

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        XCTAssertTrue(service.failure?.message.contains("E2EE handshake timeout") == true,
                      "легаси-ключ без envelope обязан провалиться по таймауту: \(service.failure?.message ?? "nil")")
        XCTAssertFalse(service.session?.isE2EE ?? true)
    }

    /// Терминальные переходы ретируют ключ: hangup активного звонка.
    func testHangupRetiresCallKey() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "hangup")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)
        XCTAssertEqual(provider.retireCallIDs, [])

        service.endActiveCall()
        await waitUntil { service.phase == .ended }
        XCTAssertTrue(provider.retireCallIDs.contains("call-1"),
                      "hangup обязан ретировать ключ звонка")
    }

    /// Терминальные переходы ретируют ключ: reject входящего.
    func testRejectIncomingRetiresCallKey() async throws {
        let transport = MockCallTransport()
        transport.rejectResult = .success(try decodeCall(
            callJSON(id: "call-in", status: "declined", endReason: "declined")))
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, audio: audio, keyProvider: provider)

        service.handleRealtimeEvent(type: "call.invite",
                                    call: try decodeCall(callJSON(id: "call-in")),
                                    fallbackChat: nil)
        service.rejectIncoming()
        await waitUntil { service.phase == .ended }
        XCTAssertTrue(provider.retireCallIDs.contains("call-in"),
                      "reject обязан ретировать ключ звонка")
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
        let audio = RecordingAudioSession()
        let service = makeService(transport, audio: audio)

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
        XCTAssertGreaterThanOrEqual(audio.deactivationCount, 1,
                                    "аудиосессию обязаны освободить после провала")
    }

    func testIncomingRejectEndsCall() async throws {
        let transport = MockCallTransport()
        transport.rejectResult = .success(try decodeCall(
            callJSON(id: "call-11", status: "declined", endReason: "declined")))
        let audio = RecordingAudioSession()
        let callKit = RecordingCallKit()
        let service = makeService(transport, callKit: callKit, audio: audio)

        let invite = try decodeCall(callJSON(id: "call-11"))
        service.handleRealtimeEvent(type: "call.invite", call: invite, fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)
        XCTAssertEqual(callKit.beginBackgroundTaskCount, 1)

        service.rejectIncoming()
        await waitUntil { service.phase == .ended }
        XCTAssertEqual(transport.rejectedIDs, ["call-11"])
        XCTAssertEqual(service.session?.endReason, "declined")
        XCTAssertEqual(NXCallText.endTitle(service.session!), "Вы отклонили звонок")
        XCTAssertGreaterThanOrEqual(callKit.endBackgroundTaskCount, 1,
                                    "отклонение обязано отпустить фоновое время звонка")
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

    // MARK: - CallKit: жизненный цикл

    /// Главное требование: CallKit «connected» появляется не в момент
    /// серверного accept, а только после медиа и подтверждённого E2EE.
    func testCallKitConnectedOnlyAfterMediaAndE2EE() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)

        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)
        XCTAssertEqual(callKit.outgoingReports.count, 1)
        XCTAssertEqual(callKit.firstOutgoingHasVideo ?? true, false)
        XCTAssertEqual(media.receivedCallID, "call-1",
                       "исходящий connect обязан получить серверный callID")
        XCTAssertTrue(callKit.connectedReports.isEmpty,
                      "connected до E2EE — фальшивое состояние системного экрана")
        await confirmE2EEAndWaitActive(service, media: media)
        XCTAssertEqual(callKit.connectedReports, ["call-1"],
                       "connected отправляется ровно один раз после медиа и E2EE")
        XCTAssertGreaterThanOrEqual(audio.activationAttempts, 0)
    }

    func testCallKitConnectedNotReportedWhenMediaFailsClosed() async throws {
        let transport = MockCallTransport()
        transport.createResult = .success(try decodeCall(callJSON(id: "call-2", withLiveKit: true)))
        transport.fetchResult = .success(try decodeCall(
            callJSON(id: "call-2", status: "active", withLiveKit: true)))
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-2", status: "ended", endReason: "failed")))
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, callKit: callKit, audio: audio)

        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-2" }
        audio.simulateCallKitActivation(isVideo: false, service: service)
        let accepted = try decodeCall(callJSON(id: "call-2", status: "active"))
        service.handleRealtimeEvent(type: "call.accept", call: accepted, fallbackChat: nil)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-2"] }
        XCTAssertTrue(callKit.connectedReports.isEmpty,
                      "CallKit не должен показывать connected для несостоявшегося медиа")
        XCTAssertEqual(callKit.lastEndReason, NXCallEndReason.failed)
    }

    /// Ответ из приложения не идёт напрямую в REST, пока системный экран жив:
    /// сначала CXAnswerCallAction, иначе аудиосессия не активируется.
    func testIncomingAnswerFromAppRequestsSystemAnswerOnce() async throws {
        let transport = MockCallTransport()
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: "call-30", status: "active", withLiveKit: true)))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)

        let invite = try decodeCall(callJSON(id: "call-30"))
        service.handleRealtimeEvent(type: "call.invite", call: invite, fallbackChat: nil)
        XCTAssertEqual(callKit.incomingReports.count, 1)
        XCTAssertEqual(audio.preparedVideos.count, 1,
                       "категория подготавливается до отчёта о входящем")
        XCTAssertEqual(callKit.beginBackgroundTaskCount, 1,
                       "входящий звонок обязан взять фоновое время до ответа")

        service.acceptIncoming()
        XCTAssertEqual(callKit.requestedAnswers, ["call-30"])
        XCTAssertTrue(transport.acceptedIDs.isEmpty,
                      "без системного ответа accept не должен уйти на сервер")
        service.acceptIncoming()
        XCTAssertEqual(callKit.requestedAnswers, ["call-30"],
                       "повторное нажатие не порождает второй CXAnswerCallAction")
        XCTAssertTrue(transport.acceptedIDs.isEmpty)

        audio.simulateCallKitActivation(isVideo: false, service: service)
        service.systemAnswer(callID: "call-30")
        await waitUntil { media.connectedURL != nil }
        XCTAssertEqual(transport.acceptedIDs, ["call-30"])
        XCTAssertEqual(callKit.endBackgroundTaskCount, 1,
                       "после серверного accept фоновое время входящего звонка отпускается")
        await confirmE2EEAndWaitActive(service, media: media)
    }

    /// Если CallKit-ответ недоступен, звонок продолжается в приложении:
    /// accept идёт напрямую, аудиосессия активируется вручную.
    func testSystemAnswerFailureFallsBackToDirectAccept() async throws {
        let transport = MockCallTransport()
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: "call-31", status: "active", withLiveKit: true)))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)

        let invite = try decodeCall(callJSON(id: "call-31"))
        service.handleRealtimeEvent(type: "call.invite", call: invite, fallbackChat: nil)
        service.acceptIncoming()
        XCTAssertEqual(callKit.requestedAnswers, ["call-31"])
        service.systemAnswerRequestFailed(callID: "call-31")

        await waitUntil { media.connectedURL != nil }
        XCTAssertEqual(transport.acceptedIDs, ["call-31"],
                       "без системного экрана accept обязан пройти напрямую")
        XCTAssertGreaterThanOrEqual(audio.activationAttempts, 1,
                                    "без CallKit сессию активируем сами")
        await confirmE2EEAndWaitActive(service, media: media)
    }

    func testDuplicateEndActionsEndServerCallOnce() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "hangup")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        service.systemEnd(callID: "call-1")
        service.systemEnd(callID: "call-1")
        await waitUntil { service.phase == .ended }
        XCTAssertEqual(transport.endedIDs, ["call-1"],
                       "повторный конец не должен слать второй POST /end")
        XCTAssertEqual(callKit.endedReports.count, 1)
    }

    func testRingTimeoutReportsUnansweredToCallKit() async throws {
        let transport = MockCallTransport()
        transport.createResult = .success(try decodeCall(
            callJSON(id: "call-timeout",
                     ringExpiresAt: "2020-01-01T00:00:00Z")))
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, callKit: callKit, audio: audio)

        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil(2) { service.phase == .ended }
        XCTAssertEqual(service.session?.endReason, "timeout")
        XCTAssertEqual(callKit.lastEndReason, NXCallEndReason.unanswered,
                       "неответ — unanswered, а не «соединение»")
        XCTAssertGreaterThanOrEqual(audio.deactivationCount, 1)
    }

    func testRemoteEndReportsEndedAndReleasesAudio() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        let ended = try decodeCall(callJSON(id: "call-1", status: "ended",
                                            endReason: "hangup"))
        service.handleRealtimeEvent(type: "call.end", call: ended, fallbackChat: nil)
        await waitUntil { service.phase == .ended }
        XCTAssertEqual(callKit.lastEndReason, NXCallEndReason.remoteEnded)
        await waitUntil { media.disconnectCount >= 1 }
        XCTAssertGreaterThanOrEqual(audio.deactivationCount, 1,
                                    "после конца звонка аудиосессию обязаны погасить")
    }

    /// iOS 27 в редких случаях не присылает didActivate для исходящего
    /// звонка. Ждать вечно нельзя: активируем сессию сами.
    func testCallKitActivationTimeoutFallsBackToManualAudio() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport,
                                  media: media,
                                  callKit: callKit,
                                  audio: audio,
                                  audioActivationTimeout: 0.2)
        transport.createResult = .success(try decodeCall(
            callJSON(id: "call-1", withLiveKit: true)))
        transport.fetchResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "active", withLiveKit: true)))
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-1" }
        // didActivate НЕ эмулируем.
        let accepted = try decodeCall(callJSON(id: "call-1", status: "active"))
        service.handleRealtimeEvent(type: "call.accept", call: accepted, fallbackChat: nil)

        await waitUntil { media.connectedURL != nil }
        XCTAssertGreaterThanOrEqual(audio.activationAttempts, 1,
                                    "после таймаута окно CallKit активируем сами")
        await confirmE2EEAndWaitActive(service, media: media)
        XCTAssertEqual(callKit.connectedReports, ["call-1"])
    }

    /// Чистая машина идемпотентности действий CallKit.
    func testCallKitActionStateIsIdempotent() {
        var state = NXCallKitActionState()
        let call = UUID()
        XCTAssertTrue(state.beginAnswer(call))
        XCTAssertFalse(state.beginAnswer(call), "второй answer — повтор")
        XCTAssertTrue(state.beginEnd(call))
        XCTAssertFalse(state.beginEnd(call), "второй end — повтор")
        XCTAssertTrue(state.beginMute(call))
        XCTAssertFalse(state.beginMute(call), "mute в полёте — не дублируем")
        state.finishMute(call)
        XCTAssertTrue(state.beginMute(call))
        state.forget(call)
        XCTAssertTrue(state.beginAnswer(call), "новый звонок с тем же UUID — новое действие")
    }

    // MARK: - Mute

    func testInAppMuteSyncsToCallKitAndEchoIsIdempotent() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        service.toggleMute()
        await waitUntil { media.micChanges == [false] }
        XCTAssertEqual(service.session?.isMuted, true)
        XCTAssertEqual(callKit.muteSyncs.count, 1)
        XCTAssertEqual(callKit.firstMuteSyncMuted, true)

        // Эхо системного mute: состояние уже такое, медиа не трогаем повторно.
        var result: Bool?
        service.systemMute(callID: "call-1", muted: true) { result = $0 }
        XCTAssertEqual(result, true)
        XCTAssertEqual(media.micChanges, [false])

        service.toggleMute()
        await waitUntil { media.micChanges == [false, true] }
        XCTAssertEqual(service.session?.isMuted, false)
        XCTAssertEqual(callKit.muteSyncs.count, 2)
        XCTAssertEqual(callKit.lastMuteSyncMuted, false)
    }

    // MARK: - Маршрут и прерывания

    func testRouteChangeUpdatesSessionState() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        audio.currentRoute = .bluetooth
        audio.onRouteChange?(.bluetooth)
        XCTAssertEqual(service.session?.audioRoute, .bluetooth)
        XCTAssertEqual(service.session?.isSpeakerOn, false,
                       "Bluetooth — не динамик, UI не должен показывать «включён»")

        service.toggleSpeaker()
        XCTAssertEqual(audio.speakerChanges, [true])
        XCTAssertEqual(service.session?.audioRoute, .speaker)
        XCTAssertEqual(service.session?.isSpeakerOn, true)
    }

    func testAudioInterruptionMutesAndResumeRestores() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        audio.onInterruption?(.began)
        await waitUntil { media.micChanges == [false] }
        XCTAssertEqual(service.session?.isMuted, true)
        XCTAssertNotNil(service.session?.notice)

        audio.onInterruption?(.ended(shouldResume: true))
        await waitUntil { media.micChanges == [false, true] }
        XCTAssertEqual(service.session?.isMuted, false)
        XCTAssertNil(service.session?.notice)
    }

    func testSystemAudioDeactivationSuspendsAndReactivationRestoresMicrophone() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        service.systemAudioDeactivated()
        await waitUntil { media.micChanges == [false] }
        XCTAssertEqual(service.session?.isMuted, true)
        XCTAssertEqual(service.callKitAudioActive, false)

        service.systemAudioActivated()
        await waitUntil { media.micChanges == [false, true] }
        XCTAssertEqual(service.session?.isMuted, false)
        XCTAssertEqual(service.callKitAudioActive, true)
    }

    /// Медиа пропало уже в активном звонке: это провал, а не «тишина».
    func testMediaFailureAfterActiveEndsCallHonestly() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, callKit: callKit, audio: audio)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        media.onStateChange?(.failed("Соединение с LiveKit потеряно"))
        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        XCTAssertTrue(service.failure?.message.contains("LiveKit") == true)
        XCTAssertEqual(callKit.lastEndReason, NXCallEndReason.failed)
        XCTAssertGreaterThanOrEqual(audio.deactivationCount, 1)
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

    func testAudioRouteLabelsAreFacts() {
        XCTAssertEqual(NXCallAudioRoute.speaker.shortTitle, "Динамик")
        XCTAssertEqual(NXCallAudioRoute.receiver.shortTitle, "Телефон")
        XCTAssertEqual(NXCallAudioRoute.bluetooth.shortTitle, "Bluetooth")
        XCTAssertTrue(NXCallAudioRoute.bluetooth.isExternal)
        XCTAssertFalse(NXCallAudioRoute.receiver.isExternal)
    }

    // MARK: - Stage-14: диагностика handshake и восстановление

    /// Таймаут обязан называть точный уровень отказа, а не «собеседник или SDK»:
    /// на этой стороне не было ни peer-конверта, ни подтверждения SDK.
    func testHandshakeTimeoutReportsPreciseMissingLevels() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  e2eeConfirmationTimeout: 0.8)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        let message = try XCTUnwrap(service.failure?.message)
        XCTAssertTrue(message.contains("E2EE"), message)
        XCTAssertTrue(message.contains("handshake timeout"), message)
        XCTAssertTrue(message.contains("Диагностика"), message)
        let stages = service.testingHandshakeStages()
        XCTAssertTrue(stages.contains(.handshakeTimedOut))
        XCTAssertTrue(stages.contains(.envelopeGenerated))
        XCTAssertLessThanOrEqual(service.testingHandshakeTrace.count, 64)
        XCTAssertFalse(service.session?.isE2EE ?? true)
    }

    /// Нормальный handshake пишет каждый этап и открывает гейт только после
    /// verified peer-конверта и E2EEState.ok.
    func testHandshakeTraceRecordsEveryStageAndGateOpening() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  callKeySender: { try await sender.send($0, chatID: $1) })
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        await waitUntil {
            service.testingHandshakeStages().contains(.envelopeSendAccepted)
        }
        await confirmE2EEAndWaitActive(service, media: media)

        let stages = service.testingHandshakeStages()
        for expected in [NXCallHandshakeStage.keyExported,
                         .envelopeGenerated, .envelopeSendStarted,
                         .envelopeSendAccepted, .mediaConnected,
                         .peerEnvelopeReceived, .peerEnvelopeVerified,
                         .sdkE2EEState, .gateOpened] {
            XCTAssertTrue(stages.contains(expected),
                          "этап \(expected.rawValue) отсутствует: \(stages)")
        }
        XCTAssertEqual(service.testingLastE2EEState, "ok")
        XCTAssertEqual(service.testingEnvelopeSendCount(forEpoch: 1), 1,
                       "первый конверт эпохи уходит ровно один раз")
        XCTAssertTrue(service.session?.isE2EE == true)
        // В диагностику не попадают байты конверта/ключа: только метки/эпохи.
        XCTAssertTrue(service.testingHandshakeTrace.allSatisfy {
            !($0.detail ?? "").contains("NXEK") && !($0.detail ?? "").contains("AAA")
        })
    }

    /// Потерянный первый NXEK восстановим: повтор той же эпохи уходит (bounded),
    /// а не подавляется дедупом «раз на эпоху», иначе гейт не откроется никогда.
    func testRecoveryResendIsBoundedAndReopensHandshake() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  callKeySender: { try await sender.send($0, chatID: $1) },
                                  handshakeResendInterval: 0.05)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        await waitUntil { service.testingEnvelopeSendCount(forEpoch: 1) >= 1 }
        // Даём пройти минимальному интервалу между отправками.
        try? await Task.sleep(nanoseconds: 80_000_000)

        // Хук той же эпохи — тот же путь восстановления, что foreground/reconnect.
        service.handleMLSEpochChanged(chatId: "chat-1", epoch: 1)
        await waitUntil { service.testingEnvelopeSendCount(forEpoch: 1) >= 2 }
        for _ in 0..<8 {
            service.handleMLSEpochChanged(chatId: "chat-1", epoch: 1)
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        service.handleMLSEpochChanged(chatId: "chat-1", epoch: 1)

        let sends = service.testingEnvelopeSendCount(forEpoch: 1)
        XCTAssertGreaterThanOrEqual(sends, 2)
        XCTAssertLessThanOrEqual(sends, 4, "восстановительные отправки обязаны быть bounded")
        XCTAssertEqual(service.phase, .connecting,
                       "до peer+SDK подтверждения звонок не активируется")
        XCTAssertFalse(service.session?.isE2EE ?? true)

        // Восстановление реально завершает handshake.
        await confirmE2EEAndWaitActive(service, media: media)
        XCTAssertTrue(service.testingHandshakeStages().contains(.gateOpened))
    }

    /// Короткое окно ротации: кадры старой MLS-эпохи дают failed от SDK, но это
    /// ожидаемый разрыв — звонок не рвётся, пока новый ключ не подтверждён.
    func testSDKFailureDuringRotationGraceDoesNotKillCall() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        provider.epoch = 2
        service.handleMLSEpochChanged(chatId: "chat-1", epoch: 2)
        await waitUntil { service.installedE2EEKeyEpoch == 2 }
        XCTAssertFalse(service.session?.isE2EE ?? true,
                       "после смены эпохи E2EE не подтверждён до peer+SDK")

        // Кадр старой эпохи: SDK отдал decryption_failed в окне ротации.
        media.failE2EE("decryption_failed (remote)")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNotEqual(service.phase, .failed,
                          "ожидаемое окно ротации не должно рвать звонок")
        XCTAssertFalse(service.session?.isE2EE ?? true)

        deliverPeerEnvelope(service, epoch: 2)
        media.confirmE2EE()
        await waitUntil { service.phase == .active && service.session?.isE2EE == true }
        XCTAssertNil(service.failure)
    }

    /// Ошибка E2EE после подтверждённого звонка — настоящий провал: fail-closed,
    /// без «выглядит как активный».
    func testSDKFailureAfterConfirmationFailsClosed() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        await confirmE2EEAndWaitActive(service, media: media)

        media.failE2EE("decryption_failed (remote)")
        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        let message = try XCTUnwrap(service.failure?.message)
        XCTAssertTrue(message.contains("E2EE"), message)
        XCTAssertTrue(message.contains("decryption_failed"), message)
        XCTAssertFalse(service.session?.isE2EE ?? true,
                       "карточка ошибки не имеет права показывать подтверждённый E2EE")
        XCTAssertTrue(service.testingHandshakeStages().contains(.terminal))
    }

    /// Собеседник ушёл на новую MLS-эпоху, а локальный MLS её ещё не применил:
    /// это отдельный класс отказа (rotation wait), и таймаут обязан его назвать.
    func testPeerEpochAheadWithoutLocalMLSAdvanceIsDiagnosedAsRotationWait() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  e2eeConfirmationTimeout: 0.8)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        deliverPeerEnvelope(service, epoch: 2)

        await waitUntil {
            service.testingHandshakeStages().contains(.rotationWaitingLocalMLS)
        }
        await waitUntil { service.phase == .failed }
        let message = try XCTUnwrap(service.failure?.message)
        XCTAssertTrue(message.contains("E2EE"), message)
        XCTAssertTrue(service.testingHandshakeStages().contains(.handshakeTimedOut))
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch)
        XCTAssertFalse(service.session?.isE2EE ?? true)
    }

    /// Ранний конверт, истёкший по TTL до старта медиа, обязан быть назван в
    /// диагностике: иначе он неотличим от «собеседник не отправил конверт».
    func testExpiredEarlyEnvelopeIsNamedInTimeoutDiagnostics() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-in", status: "ended", endReason: "failed")))
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: "call-in", chatID: "chat-1", status: "active", withLiveKit: true)))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  e2eeConfirmationTimeout: 0.8,
                                  earlyEnvelopeTTL: 0.05)
        service.handleRealtimeEvent(
            type: "call.invite",
            call: try decodeCall(callJSON(id: "call-in", chatID: "chat-1")),
            fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)
        deliverPeerEnvelope(service, callID: "call-in", chatID: "chat-1", epoch: 1)
        XCTAssertTrue(service.testingHandshakeStages().contains(.earlyEnvelopeQueued))
        XCTAssertEqual(service.testingHandshakeTrace.last?.role, "callee")

        try? await Task.sleep(nanoseconds: 120_000_000) // TTL 0.05 с истёк
        service.acceptIncoming()
        await waitUntil { media.connectedURL != nil }
        await waitUntil { service.phase == .failed }

        let message = try XCTUnwrap(service.failure?.message)
        XCTAssertTrue(message.contains("E2EE handshake timeout"), message)
        XCTAssertTrue(message.contains("истекло"),
                      "истёкший ранний конверт обязан быть в диагностике: \(message)")
        XCTAssertTrue(service.testingHandshakeStages().contains(.handshakeTimedOut))
        XCTAssertFalse(service.session?.isE2EE ?? true)
    }

    /// Выход из аккаунта посреди handshake: поздний конверт ничего не
    /// подтверждает, ранняя очередь не переезжает в следующий звонок, ключ
    /// ретирован.
    func testDetachDuringHandshakeInvalidatesLateEnvelope() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)

        await service.detach()
        XCTAssertEqual(service.phase, .idle)
        XCTAssertNil(service.session)
        XCTAssertTrue(provider.retireCallIDs.contains("call-1"),
                      "detach обязан ретировать ключ звонка")

        let lateBytes = Self.makeEnvelopeBytes(groupId: "chat-1",
                                               callId: "call-1",
                                               epoch: 1)
        let lateEnvelope = try XCTUnwrap(CryptoBridge.parseCallKeyEnvelope(lateBytes))
        XCTAssertTrue(service.handleCallKeyPayload(lateBytes, envelope: lateEnvelope))
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch,
                     "поздний конверт после detach не подтверждает звонок")
        XCTAssertEqual(service.phase, .idle)
    }

    // MARK: - Stage-16: счётчики стадий, ранняя очередь и повторы NXEK

    /// Потерянный первый NXEK не ждёт таймаута молча: пока собеседник не
    /// подтвердил эпоху, отправка ограниченно повторяется без внешнего хука
    /// (reconnect/смена эпохи). Раньше единственный конверт уходил ровно один
    /// раз, и его потеря давала «sent=1, received=0» до handshake-таймаута.
    func testPeriodicBoundedResendRecoversLostFirstEnvelope() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  callKeySender: { try await sender.send($0, chatID: $1) },
                                  handshakeResendInterval: 0.05)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)

        await waitUntil { service.testingEnvelopeSendCount(forEpoch: 1) >= 2 }
        XCTAssertGreaterThanOrEqual(sender.sent.count, 2,
                                    "первый NXEK обязан повториться автоматически")
        XCTAssertEqual(service.testingSenderInvokedCount,
                       service.testingEnvelopeSendCount(forEpoch: 1),
                       "каждая отправка — это реальный вызов callKeySender")
        XCTAssertEqual(provider.envelopeBuilds.filter { $0.expectedEpoch == 1 }.count,
                       service.testingEnvelopeSendCount(forEpoch: 1))
        XCTAssertLessThanOrEqual(service.testingEnvelopeSendCount(forEpoch: 1), 4,
                                 "повторы обязаны быть ограничены лимитом эпохи")

        // После подтверждения собеседника и SDK повторы прекращаются, звонок
        // становится активным.
        await confirmE2EEAndWaitActive(service, media: media)
        XCTAssertEqual(service.testingPeerVerifiedCount, 1)
        let afterConfirmation = service.testingEnvelopeSendCount(forEpoch: 1)
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(service.testingEnvelopeSendCount(forEpoch: 1), afterConfirmation,
                       "после открытия гейта повторы не должны продолжаться")
    }

    /// Ранний NXEK, пришедший до call.invite (сессии ещё нет), не теряется и
    /// учитывается при дренаже: handler/received/peer verified — не нули, и
    /// звонок открывает гейт. Раньше такие конверты обрабатывались, но не
    /// попадали в счётчики, и таймаут показывал «received=0».
    func testEarlyEnvelopeBeforeCallInviteIsCountedWhenDrained() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        let callID = "diag-early-\(UUID().uuidString.prefix(8))"
        let earlyBytes = Self.makeEnvelopeBytes(groupId: "chat-1",
                                                callId: callID, epoch: 1)
        let earlyEnvelope = try XCTUnwrap(CryptoBridge.parseCallKeyEnvelope(earlyBytes))
        XCTAssertTrue(service.handleCallKeyPayload(earlyBytes, envelope: earlyEnvelope))
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch,
                     "до call.invite конверт нельзя применять")
        XCTAssertTrue(service.testingHandshakeStages().contains(.earlyEnvelopeQueued))

        transport.acceptResult = .success(try decodeCall(
            callJSON(id: callID, chatID: "chat-1", status: "active", withLiveKit: true)))
        service.handleRealtimeEvent(
            type: "call.invite",
            call: try decodeCall(callJSON(id: callID, chatID: "chat-1")),
            fallbackChat: nil)
        service.acceptIncoming()
        await waitUntil { media.connectedURL != nil }
        await waitUntil { service.confirmedPeerE2EEKeyEpoch == 1 }

        XCTAssertEqual(service.testingHandlerCalledCount, 1,
                       "ранний NXEK обработан и посчитан при дренаже")
        XCTAssertEqual(service.testingPeerVerifiedCount, 1)
        XCTAssertTrue(service.testingHandshakeStages().contains(.earlyEnvelopeDrained))
        XCTAssertTrue(service.testingHandshakeStages().contains(.peerEnvelopeReceived))
        media.confirmE2EE()
        await waitUntil { service.phase == .active }
        XCTAssertTrue(service.session?.isE2EE == true)
    }

    /// NXEK приходит на входящий звонок из VoIP-push, когда chatID ещё не
    /// известен (сессия есть, группа ключа — нет). Раньше такой конверт
    /// отклонялся как «другой group» и терялся; теперь он откладывается и
    /// проверяется, когда медиа стартовало и группа ключа известна.
    func testEnvelopeWithUnknownChatIDIsQueuedNotRejected() async throws {
        let transport = MockCallTransport()
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider)
        let callID = "diag-voip-\(UUID().uuidString.prefix(8))"
        transport.fetchResult = .failure(APIError(code: "http_404", detail: nil))
        transport.acceptResult = .success(try decodeCall(
            callJSON(id: callID, chatID: "chat-1", status: "active", withLiveKit: true)))
        service.handleVoIPPush(callID: callID, chatID: nil, kind: "audio")
        XCTAssertEqual(service.phase, .incoming)
        XCTAssertNil(service.session?.chatID)

        let bytes = Self.makeEnvelopeBytes(groupId: "chat-1", callId: callID, epoch: 1)
        let envelope = try XCTUnwrap(CryptoBridge.parseCallKeyEnvelope(bytes))
        XCTAssertTrue(service.handleCallKeyPayload(bytes, envelope: envelope))
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch)
        XCTAssertEqual(service.testingHandlerCalledCount, 1)
        XCTAssertEqual(service.testingPeerVerifiedCount, 0,
                       "до старта медиа конверт ещё не проверен")
        XCTAssertTrue(service.testingHandshakeStages().contains(.earlyEnvelopeQueued))

        service.acceptIncoming()
        await waitUntil { media.connectedURL != nil }
        await waitUntil { service.confirmedPeerE2EEKeyEpoch == 1 }
        XCTAssertEqual(service.testingPeerVerifiedCount, 1,
                       "после старта медиа группа ключа известна и конверт проверен")
        media.confirmE2EE()
        await waitUntil { service.phase == .active }
    }

    /// Таймаут различает «сервер принял» и «собеседник не получил»: при
    /// sent=1/received=0 и подтверждённом сервере карточка называет последний
    /// успешный этап и следующий недостающий (доставка NXEK собеседнику), а не
    /// просто «собеседник или SDK».
    func testTimeoutDiagnosticsNameServerAcceptedAndNextMissingStage() async throws {
        // Уникальный call_id: общий журнал диагностики живёт весь тестовый
        // прогон, и события NXEK_DELIVERY_RECEIVED/NXEK_PARSED от других
        // тестов с тем же id не должны влиять на счётчики этого таймаута.
        let callID = "diag-timeout-\(UUID().uuidString.prefix(8))"
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: callID, status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let sender = RecordingCallKeySender()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  callKeySender: { try await sender.send($0, chatID: $1) },
                                  e2eeConfirmationTimeout: 0.8)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media,
                                            callID: callID)
        await waitUntil { service.testingServerAcceptedCount == 1 }
        media.confirmE2EE()
        await waitUntil { service.phase == .failed }

        let message = try XCTUnwrap(service.failure?.message)
        XCTAssertTrue(message.contains("E2EE handshake timeout"), message)
        XCTAssertTrue(message.contains("sender вызван 1"), message)
        XCTAssertTrue(message.contains("сервер принял 1"), message)
        XCTAssertTrue(message.contains("доставлен в call-слой 0"), message)
        XCTAssertTrue(message.contains("следующий недостающий этап"), message)
        XCTAssertTrue(message.contains("доставка NXEK собеседнику"), message)
        XCTAssertTrue(service.testingLastSuccessfulStage?.contains("сервер принял NXEK") == true,
                      "последний успешный этап: \(service.testingLastSuccessfulStage ?? "nil")")
        XCTAssertTrue(service.testingNextMissingStage.contains("доставка NXEK собеседнику"),
                      service.testingNextMissingStage)
        XCTAssertEqual(service.testingSenderInvokedCount, 1)
        XCTAssertEqual(service.testingServerAcceptedCount, 1)
        XCTAssertEqual(service.testingHandlerCalledCount, 0)
        XCTAssertEqual(service.testingPeerVerifiedCount, 0)
        XCTAssertFalse(service.session?.isE2EE ?? true)
    }

    /// Если callKeySender не настроен, «создан 1» не должно выглядеть как
    /// «отправлено 1»: таймаут называет следующий недостающий этап — вызов
    /// отправки NXEK.
    func testTimeoutDiagnosticsNameMissingSenderInvocation() async throws {
        let transport = MockCallTransport()
        transport.endResult = .success(try decodeCall(
            callJSON(id: "call-1", status: "ended", endReason: "failed")))
        let media = RecordingMediaClient()
        let provider = MockCallKeyProvider()
        let audio = RecordingAudioSession()
        let service = makeService(transport, media: media, audio: audio,
                                  keyProvider: provider,
                                  e2eeConfirmationTimeout: 0.8)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: nil, audio: audio, media: media)
        await waitUntil { service.phase == .failed }
        let message = try XCTUnwrap(service.failure?.message)
        XCTAssertTrue(message.contains("NXEK: создан 1, sender вызван 0"), message)
        XCTAssertTrue(message.contains("callKeySender не вызван"), message)
        XCTAssertTrue(service.testingNextMissingStage.contains("callKeySender не вызван"),
                      service.testingNextMissingStage)
        XCTAssertEqual(service.testingSenderInvokedCount, 0)
        XCTAssertEqual(service.testingServerAcceptedCount, 0)
    }

    /// Симметрия send/receive на обоих концах: инициатор и принявший проходят
    /// одни и те же стадии — NXEK_SEND_STARTED → NXEK_SERVER_ACCEPTED →
    /// NXEK_HANDLER_CALLED → NXEK_PEER_VERIFIED → E2EE_GATE_OPENED, а журнал
    /// диагностики содержит эти события с хешированным call_id.
    func testSymmetricSendReceiveCountersAndDiagnosticsForBothRoles() async throws {
        // Инициатор
        let outgoingID = "diag-out-\(UUID().uuidString.prefix(8))"
        let outTransport = MockCallTransport()
        let outMedia = RecordingMediaClient()
        let outProvider = MockCallKeyProvider()
        let outSender = RecordingCallKeySender()
        let outAudio = RecordingAudioSession()
        let outService = makeService(outTransport, media: outMedia, audio: outAudio,
                                     keyProvider: outProvider,
                                     callKeySender: { try await outSender.send($0, chatID: $1) })
        try await startOutgoingToConnecting(outService, transport: outTransport,
                                            callKit: nil, audio: outAudio, media: outMedia,
                                            callID: outgoingID)
        await waitUntil { outService.testingServerAcceptedCount == 1 }
        XCTAssertEqual(outService.testingSenderInvokedCount, 1)
        XCTAssertEqual(outService.testingEnvelopeSendCount(forEpoch: 1), 1)
        XCTAssertTrue(deliverPeerEnvelope(outService, callID: outgoingID,
                                          chatID: "chat-1", epoch: 1))
        outMedia.confirmE2EE()
        await waitUntil { outService.phase == .active }
        XCTAssertEqual(outService.testingHandlerCalledCount, 1)
        XCTAssertEqual(outService.testingPeerVerifiedCount, 1)
        XCTAssertTrue(outService.session?.isE2EE == true)
        let outCodes = Set(NexusDiagnostics.records(
            filter: .all, search: NexusDiagnostics.hashID(outgoingID)).map(\.code))
        for code in ["CALL_CREATED", "MLS_CALL_KEY_EXPORTED", "NXEK_SEND_STARTED",
                     "NXEK_SERVER_ACCEPTED", "NXEK_HANDLER_CALLED", "NXEK_PEER_VERIFIED",
                     "LIVEKIT_CONNECT_STARTED", "LIVEKIT_CONNECTED",
                     "LIVEKIT_E2EE_STATE_OK", "E2EE_GATE_OPENED"] {
            XCTAssertTrue(outCodes.contains(code),
                          "нет события \(code) для инициатора: \(outCodes.sorted())")
        }

        // Принявший
        let incomingID = "diag-in-\(UUID().uuidString.prefix(8))"
        let inTransport = MockCallTransport()
        inTransport.acceptResult = .success(try decodeCall(
            callJSON(id: incomingID, chatID: "chat-1", status: "active", withLiveKit: true)))
        let inMedia = RecordingMediaClient()
        let inProvider = MockCallKeyProvider()
        let inSender = RecordingCallKeySender()
        let inAudio = RecordingAudioSession()
        let inService = makeService(inTransport, media: inMedia, audio: inAudio,
                                    keyProvider: inProvider,
                                    callKeySender: { try await inSender.send($0, chatID: $1) })
        inService.handleRealtimeEvent(
            type: "call.invite",
            call: try decodeCall(callJSON(id: incomingID, chatID: "chat-1")),
            fallbackChat: nil)
        inService.acceptIncoming()
        await waitUntil { inMedia.connectedURL != nil }
        await waitUntil { inService.testingServerAcceptedCount == 1 }
        XCTAssertEqual(inService.testingSenderInvokedCount, 1)
        XCTAssertEqual(inService.testingEnvelopeSendCount(forEpoch: 1), 1)
        XCTAssertTrue(inService.testingHandshakeStages().contains(.handlerCalled) == false,
                      "до получения конверта собеседника handler ещё не вызывался")
        XCTAssertTrue(deliverPeerEnvelope(inService, callID: incomingID,
                                          chatID: "chat-1", epoch: 1))
        inMedia.confirmE2EE()
        await waitUntil { inService.phase == .active }
        XCTAssertEqual(inService.testingHandlerCalledCount, 1)
        XCTAssertEqual(inService.testingPeerVerifiedCount, 1)
        XCTAssertTrue(inService.session?.isE2EE == true)
        let inCodes = Set(NexusDiagnostics.records(
            filter: .all, search: NexusDiagnostics.hashID(incomingID)).map(\.code))
        for code in ["CALL_INVITE_RECEIVED", "CALL_ACCEPTED", "MLS_CALL_KEY_EXPORTED",
                     "NXEK_SEND_STARTED", "NXEK_SERVER_ACCEPTED", "NXEK_HANDLER_CALLED",
                     "NXEK_PEER_VERIFIED", "LIVEKIT_E2EE_STATE_OK", "E2EE_GATE_OPENED"] {
            XCTAssertTrue(inCodes.contains(code),
                          "нет события \(code) для принявшего: \(inCodes.sorted())")
        }
    }
}
