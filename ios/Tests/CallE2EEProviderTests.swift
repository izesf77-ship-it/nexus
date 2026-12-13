//
//  CallE2EEProviderTests.swift
//  NEXUSTests
//
//  Продакшн-путь E2EE звонка на iOS: `NXCallKeyProviderAdapter` (мост
//  NexusCore `NXCallKeyProviding` → общий контракт `NXCallE2EEKeyProviding`) и
//  подключение сервиса через `attach(...)`.
//
//  Живой MLS/FFI здесь не поднимается (в тестовом хосте нет ни Rust-ядра, ни
//  живого LiveKit) — проверяется контракт слоя звонка: адаптер обязан быть
//  прямым пробросом id-базированных методов (groupId/callId/expectedEpoch,
//  envelope байты, retire), а attach — включать протокольный провайдер вместо
//  легаси-замыкания, чтобы MLS-handshake (epoch/envelope/retire) вообще был
//  возможен. Полный handshake двух клиентов проверяется на уровне Rust-тестов
//  (`crates/nexus-crypto`) и в harness, а не в юнит-тестах iOS.
//

import Foundation
import XCTest
@testable import Nexus

@MainActor
final class CallE2EEProviderTests: XCTestCase {

    // MARK: - Мок NexusCore-провайдера

    /// Подмена `NXCallKeyProviding` (тот же контракт, что реализует
    /// `CryptoBridge`). Считает вызовы и отдаёт заранее заданные результаты:
    /// адаптер не имеет права ни пересобирать id, ни глотать ошибки.
    fileprivate final class MockCallKeyProvider: NXCallKeyProviding {
        struct ExportCall: Equatable {
            let groupId: String
            let callId: String
            let expectedEpoch: UInt64?
        }

        struct EnvelopeCall: Equatable {
            let groupId: String
            let callId: String
            let expectedEpoch: UInt64?
        }

        struct AcceptCall: Equatable {
            let groupId: String
            let callId: String
            let envelope: Data
        }

        struct ExportResult {
            let epoch: UInt64
            let key: [UInt8]
        }

        var exportResult = ExportResult(epoch: 7, key: Array(repeating: 0x11, count: 32))
        var envelopeResult = Data([0x4E, 0x58, 0x45, 0x4B, 0x01, 0x01])
        var acceptResult: ExportResult?
        var acceptEnvelope: Data?

        var exportError: Error?
        var envelopeError: Error?
        var acceptError: Error?
        var retireError: Error?

        private(set) var exportCalls: [ExportCall] = []
        private(set) var envelopeCalls: [EnvelopeCall] = []
        private(set) var acceptCalls: [AcceptCall] = []
        private(set) var retiredCallIDs: [String] = []

        func exportCallKeyMaterial(groupId: String, callId: String,
                                   expectedEpoch: UInt64?) throws -> NXCallKeyMaterial {
            exportCalls.append(ExportCall(groupId: groupId, callId: callId,
                                          expectedEpoch: expectedEpoch))
            if let exportError { throw exportError }
            return NXCallKeyMaterial(rawKey: exportResult.key,
                                     epoch: exportResult.epoch,
                                     callId: callId)
        }

        func callKeyEnvelope(groupId: String, callId: String,
                             expectedEpoch: UInt64?) throws -> Data {
            envelopeCalls.append(EnvelopeCall(groupId: groupId, callId: callId,
                                              expectedEpoch: expectedEpoch))
            if let envelopeError { throw envelopeError }
            return envelopeResult
        }

        func acceptCallKeyEnvelope(groupId: String, callId: String,
                                   envelope: Data) throws -> NXCallKeyMaterial {
            acceptCalls.append(AcceptCall(groupId: groupId, callId: callId,
                                          envelope: envelope))
            if let acceptError { throw acceptError }
            let result = acceptResult ?? exportResult
            return NXCallKeyMaterial(rawKey: result.key, epoch: result.epoch, callId: callId)
        }

        func retireCallKey(callId: String) throws {
            retiredCallIDs.append(callId)
            if let retireError { throw retireError }
        }
    }

    // MARK: - Адаптер: прямой проброс

    func testAdapterIsTheProtocolProviderAndForwardsIDs() throws {
        let base = MockCallKeyProvider()
        // Компиляция этого присваивания — уже проверка контракта: сервис
        // принимает `any NXCallE2EEKeyProviding`, а не замыкание.
        let provider: any NXCallE2EEKeyProviding = NXCallKeyProviderAdapter(base)

        let material = try provider.exportCallKeyMaterial(groupId: "chat-42",
                                                          callId: "call-7",
                                                          expectedEpoch: 5)
        XCTAssertEqual(material.epoch, 7, "адаптер обязан вернуть материал ядра как есть")
        XCTAssertEqual(material.callId, "call-7")
        XCTAssertEqual(base.exportCalls,
                       [MockCallKeyProvider.ExportCall(groupId: "chat-42",
                                                       callId: "call-7",
                                                       expectedEpoch: 5)],
                       "groupId/callId/epoch обязаны дойти без пересборки из APICall")
        var raw = Data()
        material.withRawKeyBytes { raw = Data($0) }
        XCTAssertEqual(raw, Data(repeating: 0x11, count: 32))
        XCTAssertEqual(raw.count, 32)
    }

    func testAdapterForwardsEpochPinnedEnvelopeAndAcceptance() throws {
        let base = MockCallKeyProvider()
        let provider = NXCallKeyProviderAdapter(base)
        let localEnvelope = try provider.callKeyEnvelope(groupId: "chat-1",
                                                         callId: "call-1",
                                                         expectedEpoch: 3)
        XCTAssertEqual(localEnvelope, base.envelopeResult)
        XCTAssertEqual(base.envelopeCalls,
                       [MockCallKeyProvider.EnvelopeCall(groupId: "chat-1",
                                                         callId: "call-1",
                                                         expectedEpoch: 3)])

        let peerEnvelope = Data([0x4E, 0x58, 0x45, 0x4B, 0xDE, 0xAD, 0xBE, 0xEF])
        base.acceptResult = MockCallKeyProvider.ExportResult(epoch: 3,
                                                             key: Array(repeating: 0x22, count: 32))
        let verified = try provider.acceptCallKeyEnvelope(groupId: "chat-1",
                                                          callId: "call-1",
                                                          envelope: peerEnvelope)
        XCTAssertEqual(verified.epoch, 3)
        XCTAssertEqual(base.acceptCalls,
                       [MockCallKeyProvider.AcceptCall(groupId: "chat-1",
                                                        callId: "call-1",
                                                        envelope: peerEnvelope)],
                       "конверт собеседника обязан дойти до ядра без изменений")
    }

    func testAdapterRetireIsIdempotentAndNeverThrows() {
        let base = MockCallKeyProvider()
        // Ядро tombstones call id идемпотентно; терминальный переход уже
        // случился, поэтому ошибка retire не имеет права уронить звонок/тест.
        base.retireError = NXCallKeyError.alreadyUsed
        let provider = NXCallKeyProviderAdapter(base)
        provider.retireCallKey(callId: "call-1")
        provider.retireCallKey(callId: "call-1")
        XCTAssertEqual(base.retiredCallIDs, ["call-1", "call-1"],
                       "retire обязан дойти до ядра (повтор безопасен), а не молчать")
    }

    func testAdapterNeverSwallowsProviderErrors() {
        let base = MockCallKeyProvider()
        base.exportError = NXCallKeyError.noConfirmedPeer
        base.envelopeError = NXCallKeyError.epochMismatch(expected: 2, current: 3)
        base.acceptError = NXCallKeyError.envelopeMismatch
        let provider = NXCallKeyProviderAdapter(base)

        XCTAssertThrowsError(try provider.exportCallKeyMaterial(groupId: "chat-1",
                                                                callId: "call-1",
                                                                expectedEpoch: nil)) { error in
            XCTAssertEqual(error as? NXCallKeyError, .noConfirmedPeer)
        }
        XCTAssertThrowsError(try provider.callKeyEnvelope(groupId: "chat-1",
                                                          callId: "call-1",
                                                          expectedEpoch: nil)) { error in
            XCTAssertEqual(error as? NXCallKeyError,
                           .epochMismatch(expected: 2, current: 3))
        }
        XCTAssertThrowsError(try provider.acceptCallKeyEnvelope(groupId: "chat-1",
                                                                callId: "call-1",
                                                                envelope: Data([0x00]))) { error in
            XCTAssertEqual(error as? NXCallKeyError, .envelopeMismatch)
        }
    }

    /// `nil` expectedEpoch — «текущая эпоха», а не «без эпохи»: адаптер не
    /// подставляет 0, иначе ядро поймёт это как epoch-pin на нулевую эпоху.
    func testAdapterPreservesNilEpochAsCurrentEpoch() throws {
        let base = MockCallKeyProvider()
        let provider = NXCallKeyProviderAdapter(base)
        _ = try provider.exportCallKeyMaterial(groupId: "chat-1", callId: "call-1",
                                               expectedEpoch: nil)
        XCTAssertEqual(base.exportCalls.first?.expectedEpoch, nil)
    }

    // MARK: - attach: протокольный провайдер, sender и хуки MLSChat

    /// Записывающий sender: ровно тот канал, которым app-слой отправляет
    /// NXEK-конверт (MLSChat + APIClient). Тест проверяет, что attach сохранил
    /// именно это замыкание и передаёт в него байты без изменений.
    @MainActor
    private final class RecordingCallKeySender {
        private(set) var sent: [(bytes: Data, chatID: String)] = []

        func send(_ bytes: Data, chatID: String) async throws {
            sent.append((bytes: bytes, chatID: chatID))
        }
    }

    /// Разворачивает Optional-хранилище приватного свойства сервиса в `Any`.
    /// Mirror нужен, потому что `NXCallService` держит провайдера/sender
    /// приватными (и не должен открывать их в проде ради теста), а проверить
    /// надо ровно то, что реально осталось в объекте после `attach`/`detach`.
    private func mirrorStoredBox(_ label: String, in service: NXCallService) -> Any? {
        guard let child = Mirror(reflecting: service).children
            .first(where: { $0.label == label }) else { return nil }
        let mirror = Mirror(reflecting: child.value)
        guard mirror.displayStyle == .optional else { return child.value }
        return mirror.children.first?.value
    }

    /// `attach` — единственная точка, где app отдаёт сервису E2EE-контракт.
    /// Проверяем: (1) сохранён протокольный провайдер, а не легаси-замыкание;
    /// (2) `callKeySender` сохранён и вызывается с теми же байтами/chatID;
    /// (3) хуки MLSChat регистрирует сервис (app их не выставляет);
    /// (4) `detach` снимает sender и возвращает предыдущие хуки.
    func testAttachInstallsProtocolProviderSenderAndRoutingHooks() async throws {
        let savedEnvelopeHook = MLSChat.callKeyEnvelopeHandler
        let savedEpochHook = MLSChat.mlsEpochChangedHandler
        // «Предыдущий владелец» хуков: attach обязан его сохранить, detach —
        // вернуть. Это же отличает хук сервиса от чужого (см. п.3).
        var previousEpochHookCalled = false
        MLSChat.callKeyEnvelopeHandler = { _, _ in true }
        MLSChat.mlsEpochChangedHandler = { _, _ in previousEpochHookCalled = true }
        defer {
            MLSChat.callKeyEnvelopeHandler = savedEnvelopeHook
            MLSChat.mlsEpochChangedHandler = savedEpochHook
        }

        let base = MockCallKeyProvider()
        let adapter = NXCallKeyProviderAdapter(base)
        let sender = RecordingCallKeySender()
        let service = NXCallService()   // платформа-заглушка: attach не поднимает медиа
        let api = APIClient(baseURL: URL(string: "http://127.0.0.1:1")!)

        service.attach(api: api,
                       me: nil,
                       keyProvider: adapter,
                       callKeySender: { bytes, chatID in
                           try await sender.send(bytes, chatID: chatID)
                       })

        // (1) Провайдер — именно протокольный адаптер: легаси-замыкание не
        // умеет epoch/envelope, и handshake с ним невозможен.
        let storedProvider = mirrorStoredBox("keyProvider", in: service)
        XCTAssertNotNil(storedProvider,
                        "attach обязан сохранить NXCallE2EEKeyProviding, а не легаси-замыкание")
        XCTAssertTrue((storedProvider as? NXCallKeyProviderAdapter) === adapter,
                      "attach обязан сохранить переданный NXCallKeyProviderAdapter тем же объектом")

        // (2) Sender сохранён и вызывается с байтами/chatID без изменений:
        // это канал доставки NXEK-конверта через MLS-сообщение чата.
        let storedSenderBox = mirrorStoredBox("callKeySender", in: service)
        XCTAssertNotNil(storedSenderBox, "attach обязан сохранить callKeySender")
        let envelope = Data([0x4E, 0x58, 0x45, 0x4B, 0x01, 0x01, 0xAA])
        if let storedSender = storedSenderBox as? NXCallKeyEnvelopeSender {
            try await storedSender(envelope, "chat-1")
        } else if let storedSender = storedSenderBox as? (Data, String) async throws -> Void {
            // Fallback на случай стирания global-actor аннотации в runtime-типе
            // замыкания: контракт (байты, chatId) от этого не меняется.
            try await storedSender(envelope, "chat-1")
        } else {
            XCTFail("attach сохранил callKeySender с неожиданным типом")
        }
        XCTAssertEqual(sender.sent.count, 1, "sender обязан дойти до app-слоя")
        XCTAssertEqual(sender.sent.first?.bytes, envelope,
                       "sender не имеет права менять байты NXEK-конверта")
        XCTAssertEqual(sender.sent.first?.chatID, "chat-1",
                       "String sender-а — chatId MLS-группы, а не callId")

        // (3) Хуки MLSChat выставляет сервис, а не приложение. Без сессии его
        // обработчик отвечает false (чужой/неактивный звонок), а не true, как
        // предыдущий «владелец»: значит хук действительно заменён сервисным.
        let probe = NXCallKeyEnvelope(groupId: "chat-1", callId: "call-1", epoch: 1)
        XCTAssertEqual(MLSChat.callKeyEnvelopeHandler?(Data([0x01]), probe), false,
                       "attach обязан заменить MLSChat.callKeyEnvelopeHandler своим")
        XCTAssertNotNil(MLSChat.mlsEpochChangedHandler,
                        "attach обязан зарегистрировать MLSChat.mlsEpochChangedHandler")

        // (4) detach: сервис больше не отправляет конверты от имени старой
        // сессии и возвращает хуки прежнему владельцу.
        await service.detach()
        XCTAssertNil(mirrorStoredBox("callKeySender", in: service),
                     "detach обязан обнулить callKeySender")
        XCTAssertEqual(MLSChat.callKeyEnvelopeHandler?(Data([0x01]), probe), true,
                       "detach обязан вернуть предыдущий callKeyEnvelopeHandler")
        MLSChat.mlsEpochChangedHandler?("chat-1", 2)
        XCTAssertTrue(previousEpochHookCalled,
                      "detach обязан вернуть предыдущий mlsEpochChangedHandler")
    }
}
