import XCTest
@testable import Nexus

final class NexusTests: XCTestCase {
    // MARK: - Подписи, которые проверяет Go-сервер

    func testDeviceCertificateMessageMatchesServerFormat() {
        // internal/mvp/model.go: strings.Join(..., "|") с префиксом nexus-device-v1
        let message = DeviceIdentity.certificateMessage(
            userId: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
            deviceId: "01ARZ3NDEKTSV4RRFFQ69G5FAW",
            publicKey: "AAAA",
            issuedAt: "2026-01-01T00:00:00Z"
        )
        XCTAssertEqual(message,
                       "nexus-device-v1|01ARZ3NDEKTSV4RRFFQ69G5FAV|01ARZ3NDEKTSV4RRFFQ69G5FAW|AAAA|2026-01-01T00:00:00Z")
        XCTAssertEqual(message.split(separator: "|").count, 5)
    }

    func testRevocationMessageMatchesServerFormat() {
        // internal/mvp/auth.go: "nexus-revoke-v1|" + userID + "|" + deviceID + "|" + issuedAt
        let message = DeviceIdentity.revocationMessage(
            userId: "u1", deviceId: "d1", issuedAt: "2026-01-01T00:00:00Z"
        )
        XCTAssertEqual(message, "nexus-revoke-v1|u1|d1|2026-01-01T00:00:00Z")
        XCTAssertEqual(message.split(separator: "|").count, 4)
    }

    // MARK: - Кодирование

    func testHexRoundTrip() {
        XCTAssertEqual(Data(hexString: "00ff10"), Data([0x00, 0xFF, 0x10]))
        XCTAssertEqual(Data([0x00, 0xFF, 0x10]).hexString, "00ff10")
        XCTAssertNil(Data(hexString: "xyz"))
        XCTAssertNil(Data(hexString: "abc"))
    }

    func testULIDShape() {
        let id = ULID.generate()
        XCTAssertEqual(id.count, 26)
        XCTAssertTrue(id.allSatisfy { "0123456789ABCDEFGHJKMNPQRSTVWXYZ".contains($0) })
    }

    // MARK: - Разбор времени

    func testParsesRFC3339() {
        XCTAssertNotNil(DateParsing.date(from: "2026-12-01T21:46:43Z"))
        XCTAssertNotNil(DateParsing.date(from: "2026-12-02T05:46:43+08:00"))
    }

    /// Go сериализует time.Time как RFC3339Nano. Шесть знаков после точки —
    /// ровно тот случай, на котором ISO8601DateFormatter сдаётся.
    func testParsesRFC3339Nano() {
        guard let date = DateParsing.date(from: "2026-12-02T05:46:43.102299+08:00") else {
            return XCTFail("RFC3339Nano не разобран")
        }
        let millis = date.timeIntervalSince1970
        XCTAssertEqual(millis, 1796161603.102, accuracy: 0.002)

        let utc = DateParsing.date(from: "2026-12-02T05:46:43.102299Z")
        XCTAssertNotNil(utc)
        if let utc {
            XCTAssertEqual(utc.timeIntervalSince1970, 1796190403.102, accuracy: 0.002)
        }
    }

    func testRejectsGarbage() {
        XCTAssertNil(DateParsing.date(from: ""))
        XCTAssertNil(DateParsing.date(from: "not a date"))
    }

    // MARK: - Классификация ошибок криптоядра

    /// Ни одна из этих ошибок, кроме отсутствия состояния, не должна
    /// приводить к созданию нового клиента.
    func testCryptoErrorClassification() {
        XCTAssertTrue(CryptoBridge.classify("state has no metadata").isFirstRun)

        let unreadable = CryptoBridge.classify("state authentication failed (corrupted or wrong key)")
        XCTAssertFalse(unreadable.isFirstRun)
        if case .stateUnreadable = unreadable {} else { XCTFail("ожидался stateUnreadable") }

        let foreign = CryptoBridge.classify("state belongs to another device identity")
        XCTAssertFalse(foreign.isFirstRun)
        if case .stateForeignIdentity = foreign {} else { XCTFail("ожидался stateForeignIdentity") }

        let busy = CryptoBridge.classify("state file is already open by another writer")
        XCTAssertFalse(busy.isFirstRun)
        if case .stateBusy = busy {} else { XCTFail("ожидался stateBusy") }

        let other = CryptoBridge.classify("something else entirely")
        XCTAssertFalse(other.isFirstRun)
        if case .core = other {} else { XCTFail("ожидался core") }
    }

    // MARK: - Формы ответов

    func testMessageDecodesFromServerContract() throws {
        // Ровно то, что отдаёт internal/mvp.Message.
        let json = """
        {"message_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","chat_id":"01ARZ3NDEKTSV4RRFFQ69G5FAW",
         "chat_seq":7,"sender_id":"01ARZ3NDEKTSV4RRFFQ69G5FAX","sender_device_id":"01ARZ3NDEKTSV4RRFFQ69G5FAY",
         "client_msg_id":"6f1c2a9e-1d3b-4c5a-8e9f-0a1b2c3d4e5f","type":"mls_application",
         "payload":{"ciphertext_hex":"aa11"},"created_at":"2026-12-01T21:46:43Z"}
        """
        let message = try JSONDecoder().decode(APIMessage.self, from: Data(json.utf8))
        XCTAssertEqual(message.id, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        XCTAssertEqual(message.chatSeq, 7)
        XCTAssertEqual(message.payload["ciphertext_hex"]?.stringValue, "aa11")
    }

    func testChatDecodesWithoutTitleOrLastMessage() throws {
        // title и last_message помечены omitempty — их может не быть вовсе.
        let json = """
        {"id":"01ARZ3NDEKTSV4RRFFQ69G5FAW","type":"direct","unread_count":3,
         "last_seq":9,"created_at":"2026-12-01T21:46:43Z",
         "peer":{"id":"01ARZ3NDEKTSV4RRFFQ69G5FAX","username":"bobby","display_name":"Bobby"}}
        """
        let chat = try JSONDecoder().decode(APIChat.self, from: Data(json.utf8))
        XCTAssertNil(chat.title)
        XCTAssertNil(chat.lastMessage)
        XCTAssertEqual(chat.peer?.username, "bobby")
        XCTAssertEqual(chat.unreadCount, 3)
    }

    func testErrorBodyDecodes() throws {
        let json = """
        {"type":"https://docs.nexus.chat/errors/no_keypackage","title":"Not Found",
         "status":404,"code":"no_keypackage","detail":"no key package available for this user"}
        """
        let error = try JSONDecoder().decode(APIError.self, from: Data(json.utf8))
        XCTAssertEqual(error.code, "no_keypackage")
        XCTAssertEqual(error.errorDescription, "Устройство собеседника ещё не готово к шифрованию")
    }
}
