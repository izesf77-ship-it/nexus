import XCTest
import SwiftUI
import UIKit
@testable import Nexus

/// Сейф для тестов: настоящий Keychain в тестовом хосте живёт между запусками
/// и может отдать ключ от прошлого прогона. Здесь всё в памяти, поэтому ключ
/// каждый раз новый, а тест не зависит от состояния устройства.
private struct TestSecretStore: SecretStore {
    func load(_ name: String) -> Data? { nil }
    func saveVerified(_ data: Data, for name: String) throws {}
    func delete(_ name: String) {}

    func random(_ count: Int) throws -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }
}

final class NexusTests: XCTestCase {
    /// Ключ восстановления теперь рождается только из платформенного
    /// источника случайности, поэтому в тестах ему нужен сейф.
    private func newRecoveryKey() -> RecoveryKey {
        do {
            return try RecoveryKey.generate(using: TestSecretStore())
        } catch {
            XCTFail("не удалось сгенерировать ключ: \(error)")
            return RecoveryKey(text: "", raw: Data())
        }
    }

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

    func testVerifiedUserDecodesFromSearchPayload() throws {
        // Ровно то, что отдаёт internal/mvp.SearchUsers для подтверждённого
        // человека. Регрессия на `let verified: Bool? = nil`: синтезированный
        // декодер пропускает неизменяемое свойство с начальным значением, и
        // галочка не доезжала ни до поиска, ни до своего профиля.
        let json = """
        {"id":"01ARZ3NDEKTSV4RRFFQ69G5FAX","username":"boldygin","display_name":"MBLORD",
         "bio":"Владелец и основатель NEXUS","verified":true}
        """
        let user = try JSONDecoder().decode(APIUser.self, from: Data(json.utf8))
        XCTAssertEqual(user.verified, true, "галочка обязана доехать из JSON")
        XCTAssertEqual(user.username, "boldygin")
    }

    func testUnverifiedUserLeavesBadgeOff() throws {
        // omitempty: у обычного человека ключа нет вовсе, и это не ошибка.
        let json = """
        {"id":"01ARZ3NDEKTSV4RRFFQ69G5FAX","username":"bobby","display_name":"Bobby"}
        """
        let user = try JSONDecoder().decode(APIUser.self, from: Data(json.utf8))
        XCTAssertNil(user.verified)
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

    // MARK: - Идентичность сборки

    func testBuildStampMatchesInfoPlist() {
        // Значения пишет generate-build-config.sh: если Info.plist и Swift
        // разойдутся, пользователь увидит на экране «О приложении» одно, а в
        // манифесте артефакта — другое.
        let info = Bundle.main.infoDictionary ?? [:]
        XCTAssertEqual(BuildStamp.version, info["CFBundleShortVersionString"] as? String)
        XCTAssertEqual(BuildStamp.build, info["CFBundleVersion"] as? String)
        XCTAssertEqual(BuildStamp.commit, info["NexusCommitSHA"] as? String)
        XCTAssertEqual(BuildStamp.channel, info["NexusBuildChannel"] as? String)
        XCTAssertEqual(BuildStamp.uiFingerprint, info["NexusUIFingerprint"] as? String)
    }

    func testBuildStampMarkerIsWellFormed() {
        let parts = BuildStamp.marker.split(separator: ":", omittingEmptySubsequences: false)
        XCTAssertEqual(parts.count, 4)
        XCTAssertEqual(parts.first.map(String.init), "nexus-build-stamp")
        XCTAssertEqual(String(parts[1]), BuildStamp.commit)
        XCTAssertEqual(String(parts[2]), BuildStamp.build)
        XCTAssertEqual(String(parts[3]), BuildStamp.uiFingerprint)
        XCTAssertEqual(BuildStamp.commit.count, 40)
        XCTAssertEqual(BuildStamp.uiFingerprint.count, 64)
        XCTAssertFalse(BuildStamp.version.isEmpty)
    }

    // MARK: - Оформление

    func testLightThemeMatchesDesignTokens() {
        // Светлая тема — продуктовая: почти нейтральный фон, белые карточки,
        // один акцент. Тест падает, если кто-то поменяет токены, не обновив
        // этот список: тогда «О приложении» и скриншоты разойдутся с кодом.
        assertColor(NXColor.bg, light: 0xF6F6F9, dark: 0x090B0F)
        assertColor(NXColor.card, light: 0xFFFFFF, dark: 0x14171E)
        assertColor(NXColor.bubbleOut, light: 0xE1FFC7, dark: 0x766AC8)
        assertColor(NXColor.bubbleIn, light: 0xFFFFFF, dark: 0x212121)
        assertColor(NXColor.accent, light: 0x4E5AF2, dark: 0x8E96FF)
        assertColor(NXColor.text, light: 0x0C0E13, dark: 0xF5F6F9)
        XCTAssertEqual(NXMetric.bubbleRadius, 15, accuracy: 0.01)
    }

    // MARK: - Темы

    func testEveryBuiltInThemeIsValid() {
        for theme in NXThemeCatalog.builtIn {
            XCTAssertNoThrow(try theme.validate(), theme.id)
        }
    }

    func testThemePackageRoundTrip() throws {
        let sand = try XCTUnwrap(NXThemeCatalog.theme(id: "sand"))
        let data = try NXThemeStore.shared.encodePackage(sand)
        XCTAssertEqual(try NXThemeStore.shared.decodePackage(data), sand)
    }

    func testThemeLinkRoundTrip() throws {
        let aurora = try XCTUnwrap(NXThemeCatalog.theme(id: "aurora"))
        let link = try XCTUnwrap(NXThemeStore.shared.shareLink(for: aurora))
        XCTAssertEqual(NXThemeStore.shared.theme(fromLink: link), aurora)
    }

    func testThemeRejectsBrokenAndOversizedPackages() {
        XCTAssertThrowsError(try NXThemeStore.shared.decodePackage(Data("{}".utf8)))
        XCTAssertThrowsError(try NXThemeStore.shared.decodePackage(Data(repeating: 0, count: 70_000)))
    }

    func testReadableTextPicksContrast() {
        XCTAssertEqual(NXColorMath.readableText(on: 0xFFFFFF), 0x0C0E13)
        XCTAssertEqual(NXColorMath.readableText(on: 0x000000), 0xFFFFFF)
    }

    // MARK: - Recovery key

    /// В файл попадает ключ и username, но ни одного токена: экспорт не должен
    /// превращаться в утечку сессии.
    func testRecoveryFileContainsKeyAndNoTokens() {
        let key = "HUZYWX23GZUIUAYAUCT6EHCAEEWHDHUJ"
        let text = RecoveryKeyFile.contents(username: "anna",
                                            key: key,
                                            createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertTrue(text.contains(key))
        XCTAssertTrue(text.contains("@anna"))
        XCTAssertTrue(text.contains("NEXUS"))
        XCTAssertFalse(text.lowercased().contains("access token"))
        XCTAssertFalse(text.lowercased().contains("refresh"))
        XCTAssertFalse(text.lowercased().contains("bearer"))
    }

    func testChatBackgroundConfigRoundTrips() throws {
        var config = NXChatBackgroundConfig.default
        config.presetID = "lavender"
        config.dim = 0.25
        config.scale = 1.4
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(NXChatBackgroundConfig.self, from: data)
        XCTAssertEqual(decoded, config)
        XCTAssertEqual(decoded.preset.title, "Лаванда")
    }

    // MARK: - Ключ восстановления и escrow

    func testRecoveryKeyFormatAndRoundTrip() {
        for _ in 0..<50 {
            let key = newRecoveryKey()
            XCTAssertEqual(key.text.count, 32)
            XCTAssertEqual(key.raw.count, 20)
            XCTAssertTrue(key.text.allSatisfy { "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".contains($0) })
            XCTAssertEqual(RecoveryKey.decode(key.text), key.raw)
            XCTAssertEqual(RecoveryKey.encode(key.raw), key.text)
            // Человек получает ключ с пробелами и вставляет его как есть.
            XCTAssertEqual(RecoveryKey.parse(key.grouped), key)
            XCTAssertEqual(RecoveryKey.parse(key.text.lowercased()), key)
        }
    }

    /// 0 и 1 в алфавите не встречаются, поэтому это всегда опечатки вместо
    /// O и I — их можно исправить молча, а не отправлять человека перепечатывать.
    func testRecoveryKeyNormalisesInput() {
        let key = RecoveryKey(text: "AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQT",
                              raw: Data((0..<20).map { UInt8($0) }))
        XCTAssertEqual(RecoveryKey.parse("aaa qeay eaud aoca jbif qydi ob4i bceq t"), key)
        XCTAssertEqual(RecoveryKey.parse("AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQT"), key)
        XCTAssertEqual(RecoveryKey.parse("AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQT".replacingOccurrences(of: "O", with: "0")), key)
    }

    func testRecoveryKeyRejectsBadInput() {
        XCTAssertNil(RecoveryKey.parse(""))
        XCTAssertNil(RecoveryKey.parse("AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQ"))     // 31
        XCTAssertNil(RecoveryKey.parse("AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQTT"))   // 33
        XCTAssertNil(RecoveryKey.parse("AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQ8"))    // 8 не в алфавите
    }

    /// Вектор посчитан серверной реализацией (Go, internal/mvp/recovery.go).
    /// Если HKDF, ChaChaPoly или AAD разойдутся, escrow перестанет открываться
    /// на новом устройстве — и этот тест скажет об этом первым.
    func testEscrowInteropVectorMatchesServer() throws {
        let raw = Data((0..<20).map { UInt8($0) })
        let salt = Data((0..<32).map { UInt8(0x20 + $0) })
        let nonce = Data((0..<12).map { UInt8(0x40 + $0) })
        let seed = Data((0..<32).map { UInt8(0x60 + $0) })
        let key = RecoveryKey(text: "AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQT", raw: raw)

        XCTAssertEqual(RecoveryKey.encode(raw), key.text)
        XCTAssertEqual(RecoveryCrypto.authSecret(for: key, username: "anna").base64EncodedString(),
                       "NwXoIdxJR8hQZvI/XvJmnLpKpJFdVVrc3A4JbaKbImQ=")

        let payload = try RecoveryCrypto.seal(seed: seed, username: "anna", key: key,
                                              salt: salt, nonce: nonce)
        XCTAssertEqual(payload.version, 1)
        XCTAssertEqual(payload.kdf, "hkdf-sha256")
        XCTAssertEqual(payload.cipher, "chacha20poly1305")
        XCTAssertEqual(payload.fingerprint, "aIlNWPGPLDTUnrL0sRDgQs0PMVCk3DkkPX9jvVmMB4M=")
        XCTAssertEqual(payload.ciphertext,
                       "0mcsIdIW26VleHIhMr9Pubm1W6LnVs5Lz6FOZZBj4ZmDchTHg783bdgu6ouUvC8uQM4iiLSTFkoXKzW4aYu4df2U/e8YBa8xlCrhJ5dXX1YQCg==")
        XCTAssertEqual(try RecoveryCrypto.open(payload, username: "anna", key: key), seed)
    }

    func testEscrowRoundTripHidesSeed() throws {
        let key = newRecoveryKey()
        let seed = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let payload = try RecoveryCrypto.seal(seed: seed, username: "anna", key: key)
        XCTAssertNotEqual(payload.ciphertext, seed.base64EncodedString())
        XCTAssertFalse(payload.ciphertext.contains(seed.base64EncodedString()))
        XCTAssertEqual(try RecoveryCrypto.open(payload, username: "anna", key: key), seed)

        // Две печати одного и того же ключа не должны совпадать: соль и nonce
        // новые каждый раз.
        let second = try RecoveryCrypto.seal(seed: seed, username: "anna", key: key)
        XCTAssertNotEqual(payload.ciphertext, second.ciphertext)
        XCTAssertNotEqual(payload.kdfSalt, second.kdfSalt)
    }

    func testEscrowRejectsWrongKeyAndWrongAccount() throws {
        let key = newRecoveryKey()
        let seed = Data(repeating: 7, count: 32)
        let payload = try RecoveryCrypto.seal(seed: seed, username: "anna", key: key)

        XCTAssertThrowsError(try RecoveryCrypto.open(payload, username: "anna", key: newRecoveryKey())) { error in
            XCTAssertEqual(error as? EscrowError, .decryptionFailed)
        }
        // AAD привязан к username: блоб нельзя переклеить на другой аккаунт.
        XCTAssertThrowsError(try RecoveryCrypto.open(payload, username: "boris", key: key)) { error in
            XCTAssertEqual(error as? EscrowError, .decryptionFailed)
        }
        // Подмена fingerprint в открытом виде ловится до расшифровки.
        let tampered = EscrowPayload(version: payload.version, kdf: payload.kdf,
                                     kdfSalt: payload.kdfSalt, cipher: payload.cipher,
                                     nonce: payload.nonce, ciphertext: payload.ciphertext,
                                     fingerprint: Data(repeating: 1, count: 32).base64EncodedString())
        XCTAssertThrowsError(try RecoveryCrypto.open(tampered, username: "anna", key: key))
    }

    func testAuthSecretIsDomainSeparated() {
        let key = newRecoveryKey()
        let secret = RecoveryCrypto.authSecret(for: key, username: "anna")
        XCTAssertEqual(secret.count, 32)
        XCTAssertEqual(secret, RecoveryCrypto.authSecret(for: key, username: "ANNA"))
        XCTAssertNotEqual(secret, RecoveryCrypto.authSecret(for: key, username: "boris"))

        let escrowKey = Escrow.escrowKey(key: key.raw,
                                         salt: Data(repeating: 9, count: 32),
                                         crypto: CryptoKitPrimitives())
        XCTAssertEqual(escrowKey?.count, 32)
        XCTAssertNotEqual(secret, escrowKey ?? Data(),
                          "auth_secret и ключ escrow обязаны быть разными")
    }

    // MARK: - Email и регистрация

    func testRegistrationStartDecodesServerShape() throws {
        let raw = """
        {"intent_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","email_masked":"a***@example.org",
         "expires_in":900,"resend_after":60,"delivery":"sent"}
        """
        let start = try JSONDecoder().decode(APIRegistrationStart.self, from: Data(raw.utf8))
        XCTAssertEqual(start.intentId, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        XCTAssertEqual(start.emailMasked, "a***@example.org")
        XCTAssertEqual(start.expiresIn, 900)
        XCTAssertEqual(start.resendAfter, 60)
    }

    func testEmailErrorsReadAsInstructionsNotCodes() {
        for (code, expected) in [
            ("invalid_code", "Код не подошёл"),
            ("code_expired", "Код истёк"),
            ("email_taken", "уже есть аккаунт"),
            ("email_delivery_failed", "Не удалось отправить письмо"),
            ("account_blocked", "заблокирован"),
        ] {
            let message = APIError(code: code, detail: nil).errorDescription ?? ""
            XCTAssertTrue(message.contains(expected), "\(code): \(message)")
        }
    }

    func testRestrictionsDecodeServerShape() throws {
        let raw = """
        {"level":"restricted","reason":"Есть подтверждённые жалобы.","reason_code":"reports_upheld",
         "limits":{"messages_per_minute":3,
                   "new_chats_per_day":2,"contacts_per_day":5,"reports_per_day":2,
                   "group_messages_per_minute":1},
         "appealable":true,"restricted_until":"2026-12-10T09:00:00Z",
         "appeal":{"id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","status":"open","created_at":"2026-12-04T09:00:00Z"}}
        """
        let value = try JSONDecoder().decode(APIRestrictions.self, from: Data(raw.utf8))
        XCTAssertEqual(value.level, "restricted")
        XCTAssertEqual(value.limits.messagesPerMinute, 3)
        XCTAssertEqual(value.limits.reportsPerDay, 2)
        XCTAssertTrue(value.appealable)
        XCTAssertEqual(value.appeal?.status, "open")
        XCTAssertNotNil(value.restrictedUntil)
    }

    func testRestrictionsWithoutOptionalFieldsStillDecode() throws {
        let raw = """
        {"level":"normal","limits":{"messages_per_minute":60,
         "new_chats_per_day":100,"contacts_per_day":200,
         "reports_per_day":20},"appealable":false}
        """
        let value = try JSONDecoder().decode(APIRestrictions.self, from: Data(raw.utf8))
        XCTAssertEqual(value.level, "normal")
        XCTAssertNil(value.reason)
        XCTAssertNil(value.appeal)
        XCTAssertNil(value.restrictedUntil)
    }

    func testPendingRegistrationExpiresAndIsNotResumable() {
        let expired = PendingRegistration(
            intentId: "i", email: "a@example.org", emailMasked: "a***@example.org",
            username: "anna", recoveryKey: "KEY",
            expiresAt: Date().addingTimeInterval(-1),
            resendAvailableAt: Date().addingTimeInterval(-61))
        XCTAssertTrue(expired.isExpired)
        let fresh = PendingRegistration(
            intentId: "i", email: "a@example.org", emailMasked: "a***@example.org",
            username: "anna", recoveryKey: "KEY",
            expiresAt: Date().addingTimeInterval(600),
            resendAvailableAt: Date().addingTimeInterval(30))
        XCTAssertFalse(fresh.isExpired)
    }

    // MARK: - Код подтверждения

    func testOTPAcceptsPasteAndIgnoresNoise() {
        // Autofill inserts six digits; a person pasting from the letter often
        // brings the label and a space with them. Both must work.
        XCTAssertEqual(OTPCode.normalize("482915"), "482915")
        XCTAssertEqual(OTPCode.normalize("Ваш код: 482 915"), "482915")
        XCTAssertEqual(OTPCode.normalize("482-915"), "482915")
        XCTAssertEqual(OTPCode.normalize(" 482915\n"), "482915")
    }

    func testOTPStopsAtSixAndKeepsBackspaceWorking() {
        // A seventh digit must not be appended: the field would submit a code
        // the server rejects while the person sees six cells filled.
        XCTAssertEqual(OTPCode.normalize("4829157"), "482915")
        // Backspace is just a shorter string; the filter must not resurrect
        // the deleted digit.
        XCTAssertEqual(OTPCode.normalize("48291"), "48291")
        XCTAssertEqual(OTPCode.normalize(""), "")
        // Full-width digits are not the ASCII code the server compares.
        XCTAssertEqual(OTPCode.normalize("４８２９１５"), "")
    }

    // MARK: - Официальный канал

    func testSystemChatIsOfficialFromTheServerFlag() throws {
        let raw = """
        {"id":"01ARZ3NDEKTSV4RRFFQ69G5FAW","type":"system","official":true,
         "unread_count":2,"last_seq":4,"created_at":"2026-12-01T21:46:43Z",
         "peer":{"id":"00000000000000000000000000","username":"nexus","display_name":"NEXUS"}}
        """
        let chat = try JSONDecoder().decode(APIChat.self, from: Data(raw.utf8))
        XCTAssertTrue(chat.isOfficial)
        XCTAssertEqual(chat.displayTitle, "NEXUS")
    }

    func testSystemChatStaysOfficialWithoutTheFlag() throws {
        // Кэш, записанный до появления флага: official помечен omitempty и
        // его может не быть вовсе. Тип чата всё равно выдаёт канал.
        let raw = """
        {"id":"01ARZ3NDEKTSV4RRFFQ69G5FAW","type":"system","unread_count":0,
         "last_seq":0,"created_at":"2026-12-01T21:46:43Z"}
        """
        let chat = try JSONDecoder().decode(APIChat.self, from: Data(raw.utf8))
        XCTAssertNil(chat.official)
        XCTAssertTrue(chat.isOfficial)
    }

    func testOfficialStatusIsNotDerivedFromTheName() throws {
        // Имя «nexus» у обычного собеседника не делает его официальным:
        // галочку ставит сервер, а не совпадение строки.
        let raw = """
        {"id":"01ARZ3NDEKTSV4RRFFQ69G5FAW","type":"direct","unread_count":0,
         "last_seq":0,"created_at":"2026-12-01T21:46:43Z",
         "peer":{"id":"01ARZ3NDEKTSV4RRFFQ69G5FAX","username":"nexus","display_name":"NEXUS"}}
        """
        let chat = try JSONDecoder().decode(APIChat.self, from: Data(raw.utf8))
        XCTAssertFalse(chat.isOfficial)
    }

    func testSystemEventMessageDecodesIntoACard() throws {
        // Ровно то, что пишет internal/mvp/system.go: SystemEvent.payload.
        let raw = """
        {"message_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","chat_id":"01ARZ3NDEKTSV4RRFFQ69G5FAW",
         "chat_seq":3,"sender_id":"00000000000000000000000000",
         "sender_device_id":"00000000000000000000000001",
         "client_msg_id":"6f1c2a9e-1d3b-4c5a-8e9f-0a1b2c3d4e5f","type":"system_event",
         "payload":{"event_id":"01ARZ3NDEKTSV4RRFFQ69G5FAA","kind":"login_new_device",
                    "title":"Новый вход в аккаунт","body":"Выполнен вход с нового устройства.",
                    "fields":[{"label":"Устройство","value":"iPhone 15"},
                              {"label":"Система","value":"iOS"}],
                    "action":{"type":"sessions","label":"Проверить активные сеансы"},
                    "created_at":"2026-12-01T21:46:43Z"},
         "created_at":"2026-12-01T21:46:43Z"}
        """
        let message = try JSONDecoder().decode(APIMessage.self, from: Data(raw.utf8))
        let card = try XCTUnwrap(message.systemCard)
        XCTAssertEqual(card.eventId, "01ARZ3NDEKTSV4RRFFQ69G5FAA")
        XCTAssertEqual(card.kind, "login_new_device")
        XCTAssertEqual(card.fields?.count, 2)
        XCTAssertEqual(card.fields?.first?.value, "iPhone 15")
        XCTAssertEqual(card.action?.type, "sessions")
        XCTAssertEqual(card.createdAt, "2026-12-01T21:46:43Z")
        XCTAssertNil(card.linkURL)
    }

    func testAnnouncementCardOpensItsLink() throws {
        let raw = """
        {"message_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","chat_id":"01ARZ3NDEKTSV4RRFFQ69G5FAW",
         "chat_seq":9,"sender_id":"00000000000000000000000000",
         "sender_device_id":"00000000000000000000000001",
         "client_msg_id":"6f1c2a9e-1d3b-4c5a-8e9f-0a1b2c3d4e5f","type":"system_event",
         "payload":{"kind":"announcement","title":"Обновление",
                    "body":"Вышла новая версия.","action":{"type":"link",
                    "label":"Что нового","url":"https://nexus.chat/changelog"},
                    "created_at":"2026-12-01T21:46:43Z"},
         "created_at":"2026-12-01T21:46:43Z"}
        """
        let message = try JSONDecoder().decode(APIMessage.self, from: Data(raw.utf8))
        let card = try XCTUnwrap(message.systemCard)
        XCTAssertNil(card.eventId)
        XCTAssertEqual(card.linkURL?.absoluteString, "https://nexus.chat/changelog")
    }

    func testOrdinaryMessageCarriesNoCard() throws {
        let raw = """
        {"message_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","chat_id":"01ARZ3NDEKTSV4RRFFQ69G5FAW",
         "chat_seq":1,"sender_id":"01ARZ3NDEKTSV4RRFFQ69G5FAX",
         "sender_device_id":"01ARZ3NDEKTSV4RRFFQ69G5FAY",
         "client_msg_id":"6f1c2a9e-1d3b-4c5a-8e9f-0a1b2c3d4e5f","type":"mls_application",
         "payload":{"ciphertext_hex":"aa11"},"created_at":"2026-12-01T21:46:43Z"}
        """
        let message = try JSONDecoder().decode(APIMessage.self, from: Data(raw.utf8))
        XCTAssertNil(message.systemCard)
    }

    func testSystemCardRequiresTheOfficialSender() throws {
        // The type alone is not proof. An envelope with system_event from an
        // ordinary account is a user message wearing the official type, and
        // the client must not draw it as a card.
        let raw = """
        {"message_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","chat_id":"01ARZ3NDEKTSV4RRFFQ69G5FAW",
         "chat_seq":4,"sender_id":"01ARZ3NDEKTSV4RRFFQ69G5FAX",
         "sender_device_id":"01ARZ3NDEKTSV4RRFFQ69G5FAY",
         "client_msg_id":"6f1c2a9e-1d3b-4c5a-8e9f-0a1b2c3d4e5f","type":"system_event",
         "payload":{"kind":"announcement","title":"Не от NEXUS","body":"Подделка"},
         "created_at":"2026-12-01T21:46:43Z"}
        """
        let message = try JSONDecoder().decode(APIMessage.self, from: Data(raw.utf8))
        XCTAssertNil(message.systemCard)
    }

    // MARK: - Согласование чисел

    func testRussianPluralAgreesWithTheNumber() {
        let cases: [(Int, String)] = [
            (0, "диалогов"), (1, "диалог"), (2, "диалога"), (4, "диалога"),
            (5, "диалогов"), (10, "диалогов"),
            (11, "диалогов"), (12, "диалогов"), (13, "диалогов"), (14, "диалогов"),
            (21, "диалог"), (22, "диалога"), (25, "диалогов"),
            (101, "диалог"), (102, "диалога"), (111, "диалогов"), (112, "диалогов"),
        ]
        for (n, expected) in cases {
            XCTAssertEqual(RussianPlural.of(n, "диалог", "диалога", "диалогов"),
                           expected, "\(n)")
        }
    }

    // MARK: - Медиа

    func testMediaPayloadRoundTrip() throws {
        let media = NXMedia(mediaId: "media-1", attachmentId: "att-1", kind: .videoNote,
                            name: "clip.mov", mime: "video/quicktime", size: 1234,
                            key: Data(repeating: 1, count: 32),
                            noncePrefix: Data(repeating: 2, count: 4),
                            cipherSHA256: Data(repeating: 3, count: 32),
                            width: 480, height: 480, duration: 12.5,
                            waveform: [10, 50, 100], thumbnail: Data([0xFF, 0xD8]))
        let payload = NXMessagePayload(v: 2, text: "подпись", media: media.wire)
        let encoded = try JSONEncoder().encode(payload)

        let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        let wire = object?["media"] as? [String: Any]
        XCTAssertEqual(wire?["kind"] as? String, "video_note")
        XCTAssertEqual(wire?["attachment"] as? String, "att-1")
        XCTAssertNotNil(wire?["key"] as? String, "ключ должен ехать base64-строкой")

        let decoded = try JSONDecoder().decode(NXMessagePayload.self, from: encoded)
        XCTAssertEqual(decoded.text, "подпись")
        XCTAssertEqual(decoded.media?.kind, .videoNote)
        XCTAssertEqual(decoded.media?.attachment, "att-1")
        XCTAssertEqual(decoded.media.map(NXMedia.init(wire:))?.duration, 12.5)
        XCTAssertEqual(decoded.media.map(NXMedia.init(wire:))?.waveform, [10, 50, 100])
    }

    func testMediaKindMapsToServerKinds() {
        XCTAssertEqual(NXMediaKind.photo.uploadKind, "image")
        XCTAssertEqual(NXMediaKind.videoNote.uploadKind, "video")
        XCTAssertEqual(NXMediaKind.voice.uploadKind, "voice")
        XCTAssertEqual(NXMediaKind.document.uploadKind, "document")
    }

    func testMediaCipherRoundTripAndDeterministicResume() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let plainURL = directory.appendingPathComponent("plain.bin")
        let plain = Data((0..<(2 * 1024 * 1024 + 321)).map { UInt8($0 % 251) })
        try plain.write(to: plainURL)

        let key = NXMediaCipher.randomKey()
        let prefix = NXMediaCipher.randomNoncePrefix()
        let first = directory.appendingPathComponent("first.nxmf")
        let second = directory.appendingPathComponent("second.nxmf")
        let result = try NXMediaCipher.encrypt(fileAt: plainURL, mediaId: "m-1", to: first,
                                               key: key, noncePrefix: prefix)
        let repeated = try NXMediaCipher.encrypt(fileAt: plainURL, mediaId: "m-1", to: second,
                                                 key: key, noncePrefix: prefix)
        XCTAssertEqual(result.sha256, repeated.sha256,
                       "повторное шифрование тем же ключом должно совпадать: на этом держится resume")
        XCTAssertEqual(result.plaintextSize, Int64(plain.count))

        let output = directory.appendingPathComponent("output.bin")
        try NXMediaCipher.decrypt(fileAt: first, mediaId: "m-1", key: key,
                                  noncePrefix: prefix, to: output)
        XCTAssertEqual(try Data(contentsOf: output), plain)

        XCTAssertThrowsError(try NXMediaCipher.decrypt(fileAt: first, mediaId: "m-2", key: key,
                                                       noncePrefix: prefix, to: output),
                             "AAD привязывает блоки к mediaId")
    }

    func testThumbnailFitsTheEnvelope() {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800))
        let image = renderer.image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 100, y: 100, width: 500, height: 400))
        }
        guard let data = NXThumbnail.jpeg(from: image) else {
            return XCTFail("миниатюра не построилась")
        }
        XCTAssertLessThanOrEqual(data.count, NXMediaLimits.thumbnailBytes)
        XCTAssertNotNil(UIImage(data: data))
    }

    private func assertColor(
        _ color: Color,
        light: UInt32,
        dark: UInt32,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let lightRGB = rgb(color, style: .light)
        let darkRGB = rgb(color, style: .dark)

        XCTAssertEqual(lightRGB.0, CGFloat((light >> 16) & 0xFF) / 255, accuracy: 0.004, "light red", file: file, line: line)
        XCTAssertEqual(lightRGB.1, CGFloat((light >> 8) & 0xFF) / 255, accuracy: 0.004, "light green", file: file, line: line)
        XCTAssertEqual(lightRGB.2, CGFloat(light & 0xFF) / 255, accuracy: 0.004, "light blue", file: file, line: line)

        XCTAssertEqual(darkRGB.0, CGFloat((dark >> 16) & 0xFF) / 255, accuracy: 0.004, "dark red", file: file, line: line)
        XCTAssertEqual(darkRGB.1, CGFloat((dark >> 8) & 0xFF) / 255, accuracy: 0.004, "dark green", file: file, line: line)
        XCTAssertEqual(darkRGB.2, CGFloat(dark & 0xFF) / 255, accuracy: 0.004, "dark blue", file: file, line: line)
    }

    private func rgb(_ color: Color, style: UIUserInterfaceStyle) -> (CGFloat, CGFloat, CGFloat) {
        let traits = UITraitCollection(userInterfaceStyle: style)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        UIColor(color).resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return (red, green, blue)
    }
}

// MARK: - Присутствие, приватность и произвольные цвета

/// Контракты, которые можно проверить без сети и без Xcode-сборки: разбор
/// кадров `/v1/ws/presence`, форма настроек приватности и читаемость
/// пользовательских цветов пузырей. Тесты компилируются вместе с целью и
/// фиксируют ожидаемое поведение, чтобы протокол не разошёлся молча.
final class PresenceContractTests: XCTestCase {
    func testPresenceTypingFramesDecodeStartAndStop() throws {
        let start = #"{"type":"typing","user_id":"u1","chat_id":"c1","kind":"voice","action":"start","expires_at":"2026-12-12T10:00:06Z"}"#
        let startFrame = try JSONDecoder().decode(PresenceFrame.self, from: Data(start.utf8))
        XCTAssertFalse(startFrame.isTypingStop)
        XCTAssertEqual(startFrame.kind, "voice")
        XCTAssertEqual(startFrame.action, "start")

        let stop = #"{"type":"typing","user_id":"u1","chat_id":"c1","kind":"none","action":"stop","expires_at":"2026-12-12T10:00:00Z"}"#
        let stopFrame = try JSONDecoder().decode(PresenceFrame.self, from: Data(stop.utf8))
        XCTAssertTrue(stopFrame.isTypingStop)

        // Старый сервер не присылал action: кадр должен остаться рабочим.
        let legacy = #"{"type":"typing","user_id":"u1","chat_id":"c1","kind":"text","expires_at":"2026-12-12T10:00:06Z"}"#
        let legacyFrame = try JSONDecoder().decode(PresenceFrame.self, from: Data(legacy.utf8))
        XCTAssertFalse(legacyFrame.isTypingStop)
        XCTAssertNil(legacyFrame.action)
    }

    func testPresencePrivacyRoundTripsServerContract() throws {
        let json = #"{"privacy":"contacts","allow":["01J0AAAAAAAAAAAAAAAAAAAAAAAA"],"never":[]}"#
        let decoded = try JSONDecoder().decode(APIPresencePrivacy.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.privacy, "contacts")
        XCTAssertEqual(decoded.allow.count, 1)
        XCTAssertTrue(decoded.never.isEmpty)

        // PUT заменяет настройку целиком: все три поля обязаны уехать.
        let encoded = try JSONEncoder().encode(decoded)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["privacy"] as? String, "contacts")
        XCTAssertNotNil(object["allow"])
        XCTAssertNotNil(object["never"])
        XCTAssertEqual(try JSONDecoder().decode(APIPresencePrivacy.self, from: encoded), decoded)
    }

    func testTypingLabelsDistinguishKinds() {
        let expires = Date(timeIntervalSinceNow: 6)
        XCTAssertEqual(NXTyping(userID: "u", voice: true, kind: "voice", expiresAt: expires).label,
                       "записывает голосовое…")
        XCTAssertEqual(NXTyping(userID: "u", voice: false, kind: "photo", expiresAt: expires).label,
                       "отправляет фото…")
        // Вид по умолчанию остаётся набором текста.
        XCTAssertEqual(NXTyping(userID: "u", voice: false, expiresAt: expires).label,
                       "печатает…")
    }

    func testContrastRatioMatchesWCAG() {
        XCTAssertEqual(NXColorMath.contrastRatio(0xFFFFFF, 0x000000), 21, accuracy: 0.02)
        XCTAssertEqual(NXColorMath.contrastRatio(0xFFFFFF, 0xFFFFFF), 1, accuracy: 0.001)
        XCTAssertGreaterThan(NXColorMath.contrastRatio(0xF0F0F0, 0x101010), 15)
    }

    func testReadableTextStrictPicksTheHigherContrast() {
        // Средний серый: тёмный текст контрастнее белого.
        XCTAssertEqual(NXColorMath.readableTextStrict(on: 0x808080), 0x0C0E13)
        XCTAssertEqual(NXColorMath.readableTextStrict(on: 0x111111), 0xFFFFFF)
        XCTAssertEqual(NXColorMath.readableTextStrict(on: 0xFFFFFF), 0x0C0E13)
        XCTAssertEqual(NXColorMath.readableTextStrict(on: 0x000000), 0xFFFFFF)
    }

    func testCustomBubbleColorsChooseReadableText() {
        // Светлая заливка получает тёмный текст, тёмная — белый.
        let light = NXBubbleStyle(outgoingHex: 0xFFFFFF, incomingHex: 0xF2F2F2)
        XCTAssertEqual(hex(of: light.outgoingText), 0x0C0E13)
        XCTAssertEqual(hex(of: light.incomingText), 0x0C0E13)

        let dark = NXBubbleStyle(outgoingHex: 0x101010, incomingHex: 0x000000)
        XCTAssertEqual(hex(of: dark.outgoingText), 0xFFFFFF)
        XCTAssertEqual(hex(of: dark.incomingText), 0xFFFFFF)

        // Тема не изменилась: без своих цветов тексты берутся из палитры.
        XCTAssertNil(NXBubbleStyle.theme.outgoingContrast)
        XCTAssertFalse(NXBubbleStyle.theme.hasOverrides)
    }

    func testCustomBubbleGradientStaysReadable() {
        // Индиго → фиолетовый: белый текст читается в обеих точках и между.
        let gradient = NXBubbleStyle(outgoingHex: 0x4F46E5,
                                     incomingHex: nil,
                                     outgoingHexEnd: 0x7C3AED)
        XCTAssertTrue(gradient.hasOutgoingGradient)
        XCTAssertTrue(gradient.hasOverrides)
        XCTAssertEqual(hex(of: gradient.outgoingText), 0xFFFFFF)
        XCTAssertGreaterThanOrEqual(gradient.outgoingContrast ?? 0, 4.5)
    }

    func testCustomBubbleGradientRoundTripsAndOldConfigDecodes() throws {
        var config = NXChatBackgroundConfig.default
        config.outgoingHex = 0x4F46E5
        config.outgoingHexEnd = 0x7C3AED
        config.incomingHex = 0xF6EFE3
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(NXChatBackgroundConfig.self, from: data)
        XCTAssertEqual(decoded, config)
        XCTAssertEqual(decoded.bubbleStyle.outgoingHexEnd, 0x7C3AED)
        XCTAssertTrue(decoded.hasBubbleOverrides)

        // Конфиг, записанный до появления градиента, обязан читаться: поле
        // градиента необязательно и не должно ломать сохранённое оформление.
        let legacy = #"{"presetID":"nexus","scale":1,"offsetX":0,"offsetY":0,"dim":0,"outgoingHex":null,"incomingHex":null}"#
        let old = try JSONDecoder().decode(NXChatBackgroundConfig.self, from: Data(legacy.utf8))
        XCTAssertNil(old.outgoingHexEnd)
        XCTAssertEqual(old, NXChatBackgroundConfig.default)
    }

    private func hex(of color: Color) -> UInt32 {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return NXColorMath.hex(Double(red), Double(green), Double(blue))
    }
}
