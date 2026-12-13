//
//  MLSChatRoutingTests.swift
//  NexusTests
//
//  Роутинг call-key конвертов NXEK в MLSChat (docs/calls/E2EE.md §4/§5.1).
//
//  Проверяется ровно то, что обещает чат-слой, без живой сети и MLS-ядра:
//    * plaintext NXEK после расшифровки распознаётся ДО JSON/UTF-8-ветки и
//      никогда не становится сообщением истории/UI (в т.ч. без обработчика,
//      при отказе обработчика, при дубликатах и раннем/чужом конверте);
//    * обработчик получает байты конверта и разобранный заголовок на main actor;
//    * хук MLS-эпохи срабатывает только при реальном изменении эпохи;
//    * отправка идёт типом `mls_application` с шифротекстом, не создаёт и не
//      догоняет группу и падает fail-closed без группы/шифротекста.
//
//  Ключей и байтов конверта в логах теста нет: используются синтетические
//  заголовки и фиктивный шифротекст.
//

import Foundation
import XCTest
@testable import Nexus

@MainActor
final class MLSChatRoutingTests: XCTestCase {

    // MARK: - Синтетический NXEK v1-конверт

    /// Байты по раскладке docs/calls/E2EE.md §4.1: magic/version/kind/epoch,
    /// u16-длины, group_id, call_id, roster(32)+key(32)+confirmation(32).
    /// Содержимое хвоста для роутинга не важно — парсится только заголовок.
    private func makeCallKeyEnvelope(groupId: String = "chat-1",
                                     callId: String = "call-1",
                                     epoch: UInt64 = 7) -> Data {
        let group = Data(groupId.utf8)
        let call = Data(callId.utf8)
        var data = Data()
        data.append(contentsOf: [UInt8(ascii: "N"), UInt8(ascii: "X"),
                                 UInt8(ascii: "E"), UInt8(ascii: "K")])
        data.append(UInt8(1)) // version
        data.append(UInt8(1)) // kind: call-key confirmation
        var bigEndianEpoch = epoch.bigEndian
        withUnsafeBytes(of: &bigEndianEpoch) { data.append(contentsOf: $0) }
        data.append(UInt8((group.count >> 8) & 0xff))
        data.append(UInt8(group.count & 0xff))
        data.append(UInt8((call.count >> 8) & 0xff))
        data.append(UInt8(call.count & 0xff))
        data.append(group)
        data.append(call)
        data.append(Data(repeating: 0, count: 96))
        return data
    }

    // MARK: - Приём: распознавание и заголовок

    func testEnvelopeIsRoutedWithParsedHeaderAndNeverFallsThroughToChat() {
        let envelope = makeCallKeyEnvelope(groupId: "chat-1", callId: "call-1", epoch: 42)
        var deliveredBytes: [Data] = []
        var deliveredHeaders: [NXCallKeyEnvelope] = []
        MLSChat.callKeyEnvelopeHandler = { bytes, header in
            XCTAssertTrue(Thread.isMainThread, "обработчик обязан вызываться на main actor")
            deliveredBytes.append(bytes)
            deliveredHeaders.append(header)
            return true
        }
        defer { MLSChat.callKeyEnvelopeHandler = nil }

        // true = «это служебный конверт, в историю его отдавать нельзя».
        XCTAssertTrue(MLSChat.routeDecryptedApplicationPlaintext(envelope, chatId: "chat-1"))
        XCTAssertEqual(deliveredHeaders,
                       [NXCallKeyEnvelope(groupId: "chat-1", callId: "call-1", epoch: 42)])
        XCTAssertEqual(deliveredBytes, [envelope],
                       "обработчик получает ровно расшифрованные байты")

        // Даже если call-layer ещё не подключён, конверт не должен утечь в чат.
        MLSChat.callKeyEnvelopeHandler = nil
        XCTAssertTrue(MLSChat.routeDecryptedApplicationPlaintext(envelope, chatId: "chat-1"))
    }

    func testOrdinaryChatPayloadsAreNotRerouted() {
        MLSChat.callKeyEnvelopeHandler = { _, _ in
            XCTFail("обработчик call-key не должен видеть обычные чат-payload'ы")
            return true
        }
        defer { MLSChat.callKeyEnvelopeHandler = nil }

        let json = #"{"v":2,"text":"hello"}"#
        XCTAssertFalse(MLSChat.routeDecryptedApplicationPlaintext(Data(json.utf8), chatId: "chat-1"))
        // Legacy v1: голый UTF-8, в том числе текст, начинающийся с "{".
        XCTAssertFalse(MLSChat.routeDecryptedApplicationPlaintext(Data("plain legacy text".utf8),
                                                                 chatId: "chat-1"))
        XCTAssertFalse(MLSChat.routeDecryptedApplicationPlaintext(Data("{\"почти\":\"json\"}".utf8),
                                                                 chatId: "chat-1"))
        XCTAssertFalse(MLSChat.routeDecryptedApplicationPlaintext(Data(), chatId: "chat-1"))
    }

    func testMalformedNxekPlaintextIsDroppedNotRenderedAsText() {
        MLSChat.callKeyEnvelopeHandler = { _, _ in
            XCTFail("у битого заголовка нечего роутить")
            return true
        }
        defer { MLSChat.callKeyEnvelopeHandler = nil }

        // Магия NXEK + известная версия, но короче минимальных 18 байт
        // заголовка: испорченный служебный конверт, не текст.
        let truncated = Data([UInt8(ascii: "N"), UInt8(ascii: "X"),
                              UInt8(ascii: "E"), UInt8(ascii: "K"), 0x01])
        XCTAssertTrue(MLSChat.routeDecryptedApplicationPlaintext(truncated, chatId: "chat-1"))

        // Неизвестная версия, но известный kind (1 = call-key confirmation):
        // всё ещё служебная нагрузка, в чат её отдавать нельзя.
        var unknownVersion = makeCallKeyEnvelope()
        unknownVersion[4] = 9
        XCTAssertTrue(MLSChat.routeDecryptedApplicationPlaintext(unknownVersion, chatId: "chat-1"))

        // А обычный текст, просто начинающийся с «NXEK», — сообщение: служебные
        // байты версии/kind у него не совпадают, поведение чата не меняется.
        XCTAssertFalse(MLSChat.routeDecryptedApplicationPlaintext(Data("NXEK file name".utf8),
                                                                 chatId: "chat-1"))
    }

    // MARK: - Чужой/ранний/повторный конверт

    func testWrongGroupOrCallIsRejectedByHandlerButStillFiltered() {
        let activeChat = "chat-1"
        let activeCall = "call-1"
        var rejected: [NXCallKeyEnvelope] = []
        // Контракт NXCallService.handleCallKeyPayload: принимает только активный
        // звонок этого чата; всё остальное возвращает false.
        MLSChat.callKeyEnvelopeHandler = { _, header in
            let accepted = header.groupId == activeChat && header.callId == activeCall
            if !accepted { rejected.append(header) }
            return accepted
        }
        defer { MLSChat.callKeyEnvelopeHandler = nil }

        XCTAssertTrue(MLSChat.routeDecryptedApplicationPlaintext(
            makeCallKeyEnvelope(groupId: "chat-1", callId: "call-1"), chatId: "chat-1"))
        XCTAssertTrue(rejected.isEmpty)

        // Чужая группа: обработчик отказывает, но из истории конверт всё равно
        // выброшен (router возвращает true, decodeText вернёт nil).
        XCTAssertTrue(MLSChat.routeDecryptedApplicationPlaintext(
            makeCallKeyEnvelope(groupId: "chat-2", callId: "call-1"), chatId: "chat-1"))
        // Чужой call_id в том же чате.
        XCTAssertTrue(MLSChat.routeDecryptedApplicationPlaintext(
            makeCallKeyEnvelope(groupId: "chat-1", callId: "call-2"), chatId: "chat-1"))
        XCTAssertEqual(rejected.count, 2)
        XCTAssertEqual(rejected.map { $0.groupId }, ["chat-2", "chat-1"])
        XCTAssertEqual(rejected.map { $0.callId }, ["call-1", "call-2"])
    }

    func testDuplicateAndEarlyEnvelopeAreSafeAndNeverBecomeChat() {
        var routed = 0
        // Ранний/неактивный звонок: обработчик отказывает. Это не должно ни
        // падать, ни пропускать конверт в историю.
        MLSChat.callKeyEnvelopeHandler = { _, _ in
            routed += 1
            return false
        }
        defer { MLSChat.callKeyEnvelopeHandler = nil }

        let envelope = makeCallKeyEnvelope()
        for _ in 0..<3 {
            XCTAssertTrue(MLSChat.routeDecryptedApplicationPlaintext(envelope, chatId: "chat-1"))
        }
        XCTAssertEqual(routed, 3,
                       "at-least-once доставка: каждый дубликат роутится, фильтрация безусловна")

        // At-least-once и повторная проверка без обработчика — тоже безопасны.
        MLSChat.callKeyEnvelopeHandler = nil
        XCTAssertTrue(MLSChat.routeDecryptedApplicationPlaintext(envelope, chatId: "chat-1"))
    }

    // MARK: - Хук MLS-эпохи

    func testEpochHookFiresOnlyWhenEpochActuallyChanges() {
        var events: [(String, UInt64)] = []
        MLSChat.mlsEpochChangedHandler = { chatId, epoch in
            events.append((chatId, epoch))
        }
        defer { MLSChat.mlsEpochChangedHandler = nil }

        // nil -> 1: появилась группа/пришёл welcome, слой звонка должен узнать.
        XCTAssertTrue(MLSChat.notifyEpochChanged(chatId: "chat-1", previous: nil, current: 1))
        // Повторный commit на той же эпохе — молчание.
        XCTAssertFalse(MLSChat.notifyEpochChanged(chatId: "chat-1", previous: 1, current: 1))
        // E -> E+1: ротация во время звонка.
        XCTAssertTrue(MLSChat.notifyEpochChanged(chatId: "chat-1", previous: 1, current: 2))
        // Группы нет (current nil) — события нет.
        XCTAssertFalse(MLSChat.notifyEpochChanged(chatId: "chat-2", previous: nil, current: nil))
        XCTAssertFalse(MLSChat.notifyEpochChanged(chatId: "chat-1", previous: 2, current: 2))

        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.map { $0.0 }, ["chat-1", "chat-1"])
        XCTAssertEqual(events.map { $0.1 }, [1, 2])

        // Без зарегистрированного слоя звонка смена эпохи — безопасный no-op.
        MLSChat.mlsEpochChangedHandler = nil
        XCTAssertTrue(MLSChat.notifyEpochChanged(chatId: "chat-1", previous: 2, current: 3))
    }

    // MARK: - Отправка

    func testSendPathUsesMLSApplicationCiphertextAndNoGroupMutation() throws {
        // groupEpoch != nil — группа уже есть; callKeySendRequest не вызывает
        // ensureGroup/createGroup/addMember и не может изменить membership.
        let envelope = makeCallKeyEnvelope(epoch: 5)
        var encrypted: [(String, Data)] = []
        let request = try MLSChat.callKeySendRequest(
            envelope,
            chatId: "chat-1",
            groupEpoch: 5,
            clientMsgId: "11111111-1111-4111-8111-111111111111",
            encrypt: { chatId, plaintext in
                encrypted.append((chatId, plaintext))
                return Data([0xde, 0xad, 0xbe, 0xef])
            }
        )

        XCTAssertEqual(request.type, "mls_application")
        XCTAssertEqual(request.chatId, "chat-1")
        XCTAssertEqual(request.clientMsgId, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(request.payload.ciphertextHex, "deadbeef",
                       "в тело едет ровно шифротекст MLS, без hex-обёрток envelope")
        XCTAssertEqual(encrypted.count, 1)
        XCTAssertEqual(encrypted.map { $0.0 }, ["chat-1"], "шифруется группой чата")
        XCTAssertEqual(encrypted.map { $0.1 }, [envelope], "шифруются ровно байты конверта")
    }

    func testSendPathFailsClosedWithoutGroupOrCiphertext() {
        // Группы нет — не создаём её и не отправляем plaintext.
        XCTAssertThrowsError(try MLSChat.callKeySendRequest(
            makeCallKeyEnvelope(),
            chatId: "chat-1",
            groupEpoch: nil,
            encrypt: { _, _ -> Data? in
                XCTFail("без MLS-группы шифровать нельзя")
                return nil
            })
        ) { error in
            guard let chatError = error as? ChatCryptoError,
                  case .groupNotReady = chatError else {
                return XCTFail("ожидалась groupNotReady, получено: \(error)")
            }
        }

        // Шифрование не удалось — fail-closed, без «запасной» отправки.
        XCTAssertThrowsError(try MLSChat.callKeySendRequest(
            makeCallKeyEnvelope(),
            chatId: "chat-1",
            groupEpoch: 1,
            encrypt: { _, _ in nil })
        ) { error in
            guard let chatError = error as? ChatCryptoError,
                  case .encryptFailed = chatError else {
                return XCTFail("ожидалась encryptFailed, получено: \(error)")
            }
        }
    }

    func testDefaultClientMessageIdIsLowercaseUUID() throws {
        let request = try MLSChat.callKeySendRequest(
            makeCallKeyEnvelope(),
            chatId: "chat-1",
            groupEpoch: 1,
            encrypt: { _, _ in Data([0x01]) })
        XCTAssertNotNil(UUID(uuidString: request.clientMsgId),
                        "client_msg_id — валидный UUID")
        XCTAssertEqual(request.clientMsgId, request.clientMsgId.lowercased(),
                       "как у чат-конвертов: lower-case UUID")
    }
}
