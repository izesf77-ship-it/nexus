//
//  CallLifecycleTests.swift
//  NEXUSTests
//
//  Жизненный цикл подключения общего сервиса звонка к сессии:
//  attach/detach/re-attach, поколение подключения (generation token) и гонки,
//  точные причины отказа до подключения.
//
//  Root cause, который эти тесты закрывают: на реальном iPhone startCall()
//  видел transport == nil и показывал generic «Сессия ещё не готова. Войдите
//  заново» вЂ” хотя человек никуда не выходил, просто сервис звонка не был
//  подключён к сессии на одном из путей входа/восстановления. Здесь
//  проверяется контракт:
//    * attach() вЂ” единственная точка подключения к сессии; он идемпотентен,
//      активный звонок не сбрасывает и не оставляет старый транспорт;
//    * до attach() startCall() отказывает сразу и точно («сервис звонков ещё
//      не подключён», а не «войдите заново»), ничего не начиная (ни сессии,
//      ни медиа, ни аудиосессии);
//    * detach() синхронно (до первого await) рвёт сессию: in-flight detach не
//      может обнулить транспорт, поставленный более поздним attach();
//    * peer-confirmed E2EE-гейт и NXEK-конверт работают так же, как раньше, вЂ”
//      тесты в этом файле проходят через attach-путь и гейт не обходят.
//
//  Платформенные реализации заменены протоколами из
//  ios/Nexus/CallsCore/NXCallPlatform.swift; живого backend/LiveKit здесь нет
//  и быть не может, поэтому проверяется ровно контракт жизненного цикла,
//  а не звук на устройстве.
//

import Foundation
import XCTest
@testable import Nexus

@MainActor
final class CallLifecycleTests: XCTestCase {

    // MARK: - JSON-хелперы

    private func makeChat(id: String = "chat-1") throws -> APIChat {
        let json = """
        {"id":"\(id)","type":"direct","title":null,
         "peer":{"id":"u2","username":"boris","display_name":"Борис","avatar_url":null,"verified":true},
         "unread_count":0,"last_seq":0,"last_message":null,"created_at":null}
        """
        return try JSONDecoder().decode(APIChat.self, from: Data(json.utf8))
    }

    private func makeUser(id: String = "u-1") throws -> APIUser {
        let json = """
        {"id":"\(id)","username":"alice","display_name":"Алиса","bio":null,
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
        private(set) var fetchCallIDs: [String] = []
        private(set) var acceptedIDs: [String] = []
        private(set) var rejectedIDs: [String] = []
        private(set) var cancelledIDs: [String] = []
        private(set) var endedIDs: [String] = []
        private(set) var historyRequests = 0

        /// Задержка/сигнал для гонки detach: cancelCall «висит» в await, пока
        /// тест не успеет выполнить attach нового поколения.
        var cancelDelayNanoseconds: UInt64 = 0
        private(set) var cancelStarted = false

        /// Задержка/сигнал create для гонки: ответ старого поколения приходит
        /// уже после выхода из аккаунта и нового входа.
        var createDelayNanoseconds: UInt64 = 0
        private(set) var createStarted = false

        /// Задержка/сигнал reject. Только для ПЕРВОГО reject (его шлёт явный
        /// rejectIncoming), чтобы detach() отправил свой второй reject мгновенно.
        var rejectDelayNanoseconds: UInt64 = 0
        private(set) var rejectStarted = false

        /// Задержка истории: ответ старого поколения должен прийти уже после
        /// выхода из аккаунта и нового входа.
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

    // MARK: - Медиа-клиент-запись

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

        /// Эмулирует E2EEState.ok от SDK: ключ передан ≠ E2EE подтверждён.
        func confirmE2EE() {
            isE2EEActive = true
            onE2EEStateChange?(.active)
        }
    }

    // MARK: - Key provider (MLS-контракт без живого Rust-ядра)

    /// Полный mock `NXCallE2EEKeyProviding`: export/envelope/accept/retire.
    /// Гейт проверяет именно этот контракт, поэтому тест не подменяет его.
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

    /// Записывающий sender NXEK-конвертов: канал MLS-сообщения в чат.
    @MainActor
    private final class RecordingCallKeySender {
        private(set) var sent: [(bytes: Data, chatID: String)] = []

        func send(_ bytes: Data, chatID: String) async throws {
            sent.append((bytes: bytes, chatID: chatID))
        }
    }

    /// Минимальный v1 NXEK-wire (docs/calls/E2EE.md §4.1): магия/версия/вид,
    /// epoch, u16-длины id, id и 96 байт roster/key/confirmation.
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

    /// Доставляет «конверт собеседника» через настоящий entry point сервиса,
    /// не подменяя peer-confirmed гейт.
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

    // MARK: - CallKit / аудио-заглушки

    @MainActor
    private final class RecordingCallKit: NXCallPlatformNotifications {
        /// false вЂ” системного экрана нет: сервис активирует аудио сам.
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

    // MARK: - Сборка сервиса

    private func makePlatform(media: RecordingMediaClient,
                              callKit: RecordingCallKit,
                              audio: RecordingAudioSession) -> NXCallPlatform {
        NXCallPlatform(mediaFactory: { _ in media },
                       audio: audio,
                       notifications: callKit,
                       haptics: NXCallPlatformHapticsNoop())
    }

    /// Сервис, собранный как production-синглтон: без транспорта, то есть до
    /// attach() он честно «не подключён к сессии».
    private func makeUnattachedService(media: RecordingMediaClient,
                                       callKit: RecordingCallKit,
                                       audio: RecordingAudioSession) -> NXCallService {
        NXCallService(transport: nil,
                      platform: makePlatform(media: media, callKit: callKit, audio: audio))
    }

    // MARK: - attach в†’ startCall

    /// Главный сценарий: после attach() тот же startCall(), который на реальном
    /// устройстве падал с «Сессия ещё не готова», доходит до сервера через
    /// транспорт подключённой сессии и готовит аудиосессию.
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
                       "подключённый сервис обязан начинать звонок, а не показывать ошибку сессии")
        await waitUntil { service.session?.callID == "call-attach-1" }
        XCTAssertEqual(transport.createdChatIDs, ["chat-1"])
        XCTAssertEqual(audio.preparedVideos, [false],
                       "аудиосессия готовится только после проверки подключения")
    }

    // MARK: - startCall до attach

    /// До attach() startCall() обязан отказать сразу, точной причиной
    /// («сервис звонков ещё не подключён»), не начиная ни медиа, ни аудио,
    /// ни REST-запроса, вЂ” и НЕ просить «войти заново»: сессия восстанавливается.
    func testStartCallBeforeAttachFailsPreciselyAndStartsNoMedia() throws {
        let transport = MockCallTransport()
        transport.createResult = .success(try decodeCall(callJSON(id: "call-should-not-exist")))
        let media = RecordingMediaClient()
        let callKit = RecordingCallKit()
        let audio = RecordingAudioSession()
        let service = makeUnattachedService(media: media, callKit: callKit, audio: audio)

        service.startCall(chat: try makeChat(), kind: .audio)

        XCTAssertEqual(service.phase, .failed)
        XCTAssertEqual(service.failure?.title, "Звонки недоступны")
        let message = try XCTUnwrap(service.failure?.message)
        XCTAssertTrue(message.contains("не подключён"),
                      "причина обязана называть неподключённый сервис звонков: \(message)")
        XCTAssertFalse(message.contains("Войдите заново") || message.contains("Войдите снова"),
                       "до attach() сессия восстанавливается вЂ” просить вход нельзя: \(message)")
        XCTAssertNil(service.session)
        XCTAssertTrue(transport.createdChatIDs.isEmpty, "до подключения сессии REST-запрос не уходит")
        XCTAssertTrue(audio.preparedVideos.isEmpty, "до подключения сессии аудиосессия не готовится")
        XCTAssertNil(media.connectedCallID, "до подключения сессии медиа не поднимается")
        XCTAssertNil(service.testingTransport)

        // Второй путь старта звонка (из профиля) обязан отказать так же точно.
        service.dismiss()
        service.startCall(with: try makeUser(), kind: .audio, existingChat: nil)
        XCTAssertEqual(service.phase, .failed)
        XCTAssertTrue(service.failure?.message.contains("не подключён") == true,
                      "startCall(with:) до attach() обязан назвать настоящую причину")
        XCTAssertTrue(transport.createdChatIDs.isEmpty)
        XCTAssertNil(media.connectedCallID)
    }

    /// Карточка «сервис ещё не подключён» вЂ” не терминальная ошибка: как только
    /// attach() подключил сессию, она исчезает и звонок можно повторить.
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

        XCTAssertEqual(service.phase, .idle, "attach снимает устаревшую карточку «не подключён»")
        XCTAssertNil(service.failure)
        XCTAssertTrue(transport.createdChatIDs.isEmpty, "attach не начинает звонок сам")

        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-healed" }
        XCTAssertEqual(transport.createdChatIDs, ["chat-1"],
                       "после attach повторное нажатие обязано дойти до сервера")
    }

    /// После реального выхода (detach) просить войти вЂ” правильно и это
    /// единственный случай такого текста.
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
        XCTAssertTrue(message.contains("Войдите"),
                      "после реального выхода причиной обязан быть вход: \(message)")
        XCTAssertTrue(transport.createdChatIDs.isEmpty,
                      "после выхода звонок не должен уйти со старым транспортом")
    }

    /// detach() сразу после attach() (без ожиданий между вызовами) обязан
    /// закончиться detached: реальный выход сильнее только что поставленного
    /// подключения, и транспорт не имеет права остаться в сервисе.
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
                       "detach обязан начать новое поколение подключения")
    }

    // MARK: - detach: очистка

    /// detach() рвёт всё, что принадлежало сессии: транспорт, me, MLS-провайдер,
    /// sender конвертов, историю, медиа; активный звонок завершается на сервере,
    /// ключ ретируется, CallKit/аудио гасятся.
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

        // Входящий принят и медиа подключено: detach должен погасить живой звонок.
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
                             "detach обязан начать новое поколение подключения")
        XCTAssertNil(service.testingTransport, "detach не имеет права оставлять старый транспорт")
        XCTAssertNil(service.testingMe)
        XCTAssertNil(service.testingKeyProvider, "detach обязан очищать MLS-провайдера")
        XCTAssertNil(service.testingCallKeySender, "detach обязан очищать sender конвертов")
        XCTAssertEqual(service.phase, .idle)
        XCTAssertNil(service.session)
        XCTAssertTrue(service.history.isEmpty)
        XCTAssertEqual(transport.endedIDs, ["call-detach"],
                       "живой звонок обязан завершиться на сервере")
        await waitUntil { media.disconnectCount >= 1 }
        XCTAssertGreaterThanOrEqual(audio.deactivationCount, 1,
                                    "аудиосессия обязана освободиться после выхода")
        XCTAssertTrue(provider.retireCallIDs.contains("call-detach"),
                      "ключ звонка обязан быть ретирован при выходе")
    }

    // MARK: - attach/detach гонки

    /// attach() во время уже начавшегося detach(): синхронная часть detach
    /// выполнилась до await, а его хвост (завершение старого звонка) не имеет
    /// права снять транспорт/провайдера новой сессии.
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

        // detach уходит в await на cancelCall старого звонка.
        let detachTask = Task { @MainActor in
            await service.detach()
        }
        await waitUntil { slowOld.cancelStarted }

        // Быстрый повторный вход, пока detach ещё не завершился.
        service.attach(api: makeAPI(),
                       me: try makeUser(),
                       keyProvider: provider,
                       transport: fresh)
        XCTAssertTrue(service.isAttached)
        XCTAssertEqual(service.attachmentGeneration, 3,
                       "attach во время detach обязан начать новое поколение")

        await detachTask.value

        XCTAssertTrue(service.isAttached,
                      "хвост detach не имеет права снимать новое подключение")
        XCTAssertEqual(service.attachmentState, .attached)
        XCTAssertNotNil(service.testingTransport)
        XCTAssertNotNil(service.testingKeyProvider,
                        "хвост detach не имеет права очищать провайдера новой сессии")

        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-new" }
        XCTAssertEqual(fresh.createdChatIDs, ["chat-1"],
                       "новый звонок обязан уйти в транспорт новой сессии")
        XCTAssertEqual(slowOld.createdChatIDs, ["chat-1"],
                       "в транспорте старой сессии не должно быть нового звонка")
        XCTAssertEqual(slowOld.cancelledIDs, ["call-old"],
                       "старый звонок обязан завершиться ровно один раз")
    }

    /// Ответ createCall старого поколения, пришедший уже после detach и нового
    /// входа, не имеет права переписать новую сессию и не должен оставить
    /// звонок звенящим на сервере.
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
        XCTAssertNil(service.session?.callID, "серверный call_id ещё не получен")

        // Выход из аккаунта, пока create висит в ответе сервера, затем новый вход.
        await service.detach()
        service.attach(api: makeAPI(), me: try makeUser(), transport: fresh)
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-new-create" }

        // Старый ответ приходит уже после нового входа.
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(service.session?.callID, "call-new-create",
                       "ответ старого create не имеет права переписать новую сессию")
        XCTAssertEqual(service.phase, .outgoing)
        XCTAssertEqual(slowOld.cancelledIDs, ["call-old-create"],
                       "старый звонок обязан быть погашен на сервере, а не звенеть")
        XCTAssertEqual(fresh.createdChatIDs, ["chat-1"])
    }

    /// Ответ reject старого поколения не имеет права закрыть карточкой
    /// «отклонён» новый входящий звонок новой сессии.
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

        // Пока старый reject летит, сессия меняется и приходит новый входящий.
        await service.detach()
        service.attach(api: makeAPI(), me: try makeUser(), transport: freshTransport)
        service.handleRealtimeEvent(type: "call.invite",
                                    call: try decodeCall(callJSON(id: "call-new-in")),
                                    fallbackChat: nil)
        XCTAssertEqual(service.phase, .incoming)
        XCTAssertEqual(service.session?.callID, "call-new-in")

        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(service.phase, .incoming,
                       "хвост старого reject не имеет права закрыть новый входящий")
        XCTAssertEqual(service.session?.callID, "call-new-in")
        XCTAssertEqual(oldTransport.rejectedIDs, ["call-old-in", "call-old-in"],
                       "detach отправил свой reject старого звонка")
    }

    /// Быстрая последовательность attach в†’ detach в†’ attach: каждое поколение
    /// видно по generation, старый транспорт не протекает, повторный detach
    /// идемпотентен и не плодит REST-запросов.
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

        // Повторный detach: сессии уже нет, ничего не происходит и ничего не шлётся.
        await service.detach()
        XCTAssertEqual(service.attachmentGeneration, generationsAfterFirstDetach + 1)
        XCTAssertEqual(firstTransport.cancelledIDs, ["call-first"])
        XCTAssertEqual(secondTransport.cancelledIDs, ["call-second"])
        XCTAssertTrue(secondTransport.endedIDs.isEmpty,
                      "повторный detach не должен слать второй конец звонка")
        XCTAssertNil(service.testingTransport)
        XCTAssertEqual(service.attachmentState, .signedOut)
    }

    // MARK: - re-attach (refresh / foreground / offline restore)

    /// Повторный attach (token refresh / возврат из фона) заменяет транспорт, но
    /// не сбрасывает живой звонок: серверные запросы живого звонка идут уже
    /// через новый транспорт, старого в сервисе не остаётся.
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

        // «Token refresh / foreground»: attach вызывается снова с новым api.
        service.attach(api: makeAPI(),
                       me: try makeUser(),
                       keyProvider: provider,
                       transport: newTransport)

        XCTAssertTrue(service.isAttached)
        XCTAssertEqual(service.attachmentGeneration, 2)
        XCTAssertEqual(service.session?.callID, "call-refresh",
                       "повторный attach не имеет права сбрасывать живой звонок")
        XCTAssertEqual(service.phase, .outgoing)

        // Собеседник принял; WS-событие без токена вЂ” свежий токен добирается
        // REST-опросом уже через транспорт новой сессии.
        let accepted = try decodeCall(callJSON(id: "call-refresh", status: "active"))
        service.handleRealtimeEvent(type: "call.accept", call: accepted, fallbackChat: nil)

        await waitUntil { media.connectedCallID == "call-refresh" }
        XCTAssertTrue(newTransport.fetchCallIDs.contains("call-refresh"),
                      "живой звонок после refresh обязан ходить через новый транспорт")
        XCTAssertTrue(oldTransport.fetchCallIDs.isEmpty,
                      "старый транспорт не должен получать запросы нового поколения")
        XCTAssertEqual(media.receivedE2EEKey?.count ?? 0, 32,
                       "E2EE-ключ обязан дойти до медиа и после повторного attach")
    }

    /// Повторный attach не дублирует MLSChat-хуки: detach возвращает ровно того
    /// предыдущего владельца, который был до первого attach, а не собственный
    /// вложенный обработчик.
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

        // Хук принадлежит сервису (без сессии отвечает false), а не прежнему true.
        XCTAssertEqual(MLSChat.callKeyEnvelopeHandler?(Data([0x01]), probe), false,
                       "attach обязан заменить MLSChat.callKeyEnvelopeHandler своим")
        XCTAssertNotNil(MLSChat.mlsEpochChangedHandler)

        await service.detach()

        XCTAssertEqual(MLSChat.callKeyEnvelopeHandler?(Data([0x01]), probe), true,
                       "detach обязан вернуть прежний callKeyEnvelopeHandler")
        MLSChat.mlsEpochChangedHandler?("chat-1", 2)
        XCTAssertEqual(previousEpochHookCalls, 1,
                       "двойной attach не должен ставить вложенные хуки")
    }

    // MARK: - Поколение подключения: история

    /// Ответ истории старого поколения не имеет права попасть в новую сессию:
    /// generation token отбрасывает его после detach/attach.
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
                       "caller получает свой ответ как есть")
        XCTAssertTrue(service.history.isEmpty,
                      "история прошлого поколения не должна попасть в новую сессию")

        let freshResult = await service.loadHistory()
        XCTAssertEqual(freshResult.map(\.id), ["call-fresh"])
        XCTAssertEqual(service.history.map(\.id), ["call-fresh"])
    }

    // MARK: - E2EE: гейт не обходится жизненным циклом

    /// Жизненный цикл не меняет E2EE-контракт: после attach и с подключённым
    /// медиа фаза active всё равно недоступна, пока SDK не подтвердил E2EE и
    /// собеседник не подтвердил ту же MLS-эпоху через NXEK-конверт.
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
                       "активный звонок до подтверждённого E2EE вЂ” фальшивый успех")
        XCTAssertFalse(service.session?.isE2EE ?? true,
                       "ключ передан вЂ” это ещё не E2EE")
        XCTAssertNil(service.confirmedPeerE2EEKeyEpoch)
        XCTAssertEqual(media.receivedE2EEKey?.count ?? 0, 32,
                       "MLS-ключ обязан дойти до медиа-клиента")

        // SDK подтвердил шифрование, но peer-конверта ещё нет: active запрещён.
        media.confirmE2EE()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(service.phase, .connecting,
                       "SDK-подтверждение без peer-конверта не активирует звонок")
        XCTAssertFalse(service.session?.isE2EE ?? true)

        // Конверт собеседника для установленной эпохи вЂ” только теперь active.
        XCTAssertTrue(deliverPeerEnvelope(service))
        await waitUntil { service.phase == .active }
        XCTAssertTrue(service.session?.isE2EE == true)
        XCTAssertEqual(service.confirmedPeerE2EEKeyEpoch, 1)
    }

    /// detach вычищает E2EE-контракт: после выхода звонок не может уйти с
    /// провайдером/sender-ом прошлой сессии, а новый запуск без провайдера
    /// обязан провалиться fail-closed, а не поднять plaintext-медиа.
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

        // Новая сессия без провайдера: медиа не имеет права подняться вообще.
        service.attach(api: makeAPI(), me: try makeUser(), transport: transport)
        XCTAssertNil(service.testingKeyProvider,
                     "attach без провайдера обязан очищать провайдера прошлой сессии")
        service.startCall(chat: try makeChat(), kind: .audio)
        await waitUntil { service.session?.callID == "call-plain" }
        let accepted = try decodeCall(callJSON(id: "call-plain", status: "active"))
        service.handleRealtimeEvent(type: "call.accept", call: accepted, fallbackChat: nil)

        await waitUntil { service.phase == .failed && transport.endedIDs == ["call-plain"] }
        XCTAssertNil(media.connectedCallID,
                     "без MLS-ключа медиаканал не должен подниматься")
        XCTAssertTrue(service.failure?.message.contains("E2EE") == true,
                      "причина обязана называть E2EE: \(service.failure?.message ?? "nil")")
    }
}
