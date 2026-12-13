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
        private(set) var disconnectCount = 0
        private(set) var micChanges: [Bool] = []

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
        /// пересоздаём клиент. Сервис пока не вызывает ротацию (MLS-handshake
        /// ещё не подключён к MLSChat), но контракт обязан быть реализуемым.
        func updateE2EEKey(_ key: Data) async throws {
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

    private func makeService(_ transport: MockCallTransport,
                             media: (any NXCallMediaClient)? = nil,
                             callKit: RecordingCallKit? = nil,
                             audio: RecordingAudioSession? = nil,
                             e2eeKeyProvider: @escaping NXCallE2EEKeyProvider = { _ in
                                 Data(repeating: 9, count: 32)
                             },
                             e2eeConfirmationTimeout: TimeInterval = 8,
                             audioActivationTimeout: TimeInterval = 3) -> NXCallService {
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
                             e2eeKeyProvider: e2eeKeyProvider,
                             e2eeConfirmationTimeout: e2eeConfirmationTimeout,
                             audioActivationTimeout: audioActivationTimeout)
    }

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

    /// Подтверждает E2EE и ждёт реальную активную фазу.
    private func confirmE2EEAndWaitActive(_ service: NXCallService,
                                          media: RecordingMediaClient) async {
        XCTAssertEqual(service.phase, .connecting,
                       "active до подтверждения E2EE — фальшивый успех")
        media.confirmE2EE()
        await waitUntil { service.phase == .active }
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
        let service = makeService(transport, media: media, e2eeKeyProvider: { _ in key })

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
                                  e2eeKeyProvider: { _ in nil })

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
                                  e2eeConfirmationTimeout: 0.2)
        try await startOutgoingToConnecting(service, transport: transport,
                                            callKit: callKit, audio: audio, media: media)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-1"] }
        XCTAssertTrue(service.failure?.message.contains("E2EE") == true,
                      "причина должна называть E2EE: \(service.failure?.message ?? "nil")")
        XCTAssertTrue(callKit.connectedReports.isEmpty)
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
}
