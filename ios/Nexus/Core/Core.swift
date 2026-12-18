import Foundation
import SwiftUI
import UIKit
import CryptoKit
import Security

struct AppConfig {
    let baseURL: URL

    static var current: AppConfig {
        // BuildStamp is compiled from ios/Generated and carries the endpoint the
        // build was made for: a dev IPA can point at a LAN server without
        // touching Info.plist. The plist is still read as a fallback so older
        // builds keep working.
        let candidates: [String?] = [
            BuildStamp.apiURL,
            Bundle.main.object(forInfoDictionaryKey: "NEXUS_API_URL") as? String,
        ]
        for raw in candidates {
            if let raw, let url = URL(string: raw), url.scheme != nil, url.host != nil {
                return AppConfig(baseURL: url)
            }
        }
        // The literal fallback points at the live NEXUS stand. It must be a
        // resolvable HTTPS endpoint: api.nexus.chat is not delegated yet and
        // made a fresh install look "offline" before the first request.
        return AppConfig(baseURL: URL(string: "https://nexus.valhalla.zoomix-one.ru")!)
    }
}

// Оформление живёт в Design/NexusTheme.swift (NXColor / NXFont / NXMetric).

enum KeychainError: LocalizedError {
    case status(OSStatus, String)

    var errorDescription: String? {
        switch self {
        case let .status(code, op):
            return "Keychain \(op) failed (OSStatus \(code))"
        }
    }
}

enum KeychainStore {
    private static let service = "chat.nexus.app"

    static func save(_ data: Data, for key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status, "save \(key)") }
    }

    /// Writes the value and reads it back. Callers that guard long-lived
    /// identity keys must use this: a silently dropped write means the key is
    /// gone on the next launch.
    static func saveVerified(_ data: Data, for key: String) throws {
        try save(data, for: key)
        guard let stored = load(key), stored == data else {
            throw KeychainError.status(errSecIO, "verify \(key)")
        }
    }

    static func load(_ key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    static func delete(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Регистрация, начатая и не завершённая. Лежит в Keychain, потому что внутри
/// recovery key: если приложение закроется между кодом и подтверждением,
/// человек не должен потерять ключ, который уже запечатан на сервере.
struct PendingRegistration: Codable, Equatable {
    let intentId: String
    let email: String
    let emailMasked: String
    let username: String
    let recoveryKey: String
    var expiresAt: Date
    var resendAvailableAt: Date

    var isExpired: Bool { expiresAt <= Date() }
}

enum PendingRegistrationStore {
    private static let tag = "pendingRegistration"

    static func save(_ pending: PendingRegistration) throws {
        let data = try JSONEncoder().encode(pending)
        try KeychainStore.saveVerified(data, for: tag)
    }

    static func load() -> PendingRegistration? {
        guard let data = KeychainStore.load(tag),
              let pending = try? JSONDecoder().decode(PendingRegistration.self, from: data)
        else { return nil }
        if pending.isExpired {
            delete()
            return nil
        }
        return pending
    }

    static func delete() {
        KeychainStore.delete(tag)
    }
}

/// The device identity is the account signing key plus the device ULID.
/// Both are permanent: losing the account key means losing the ability to
/// prove ownership of every device certificate ever issued for this install.
/// Therefore every write is verified and every failure is surfaced, never
/// papered over with a freshly generated key.
struct DeviceIdentity {
    let deviceId: String
    let accountKey: Curve25519.Signing.PrivateKey

    private static let accountKeyTag = "accountKey"
    private static let deviceIdTag = "deviceId"

    static func loadOrCreate() throws -> DeviceIdentity {
        let accountKey = try loadOrCreateAccountKey()
        let deviceId = try loadOrCreateDeviceId()
        return DeviceIdentity(deviceId: deviceId, accountKey: accountKey)
    }

    private static func loadOrCreateAccountKey() throws -> Curve25519.Signing.PrivateKey {
        if let data = KeychainStore.load(accountKeyTag) {
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
                throw KeychainError.status(errSecDecode, "read \(accountKeyTag)")
            }
            return key
        }
        let key = Curve25519.Signing.PrivateKey()
        try KeychainStore.saveVerified(key.rawRepresentation, for: accountKeyTag)
        return key
    }

    private static func loadOrCreateDeviceId() throws -> String {
        if let data = KeychainStore.load(deviceIdTag), let saved = String(data: data, encoding: .utf8) {
            return saved
        }
        // Миграция с версии, где ULID лежал в UserDefaults.
        if let legacy = UserDefaults.standard.string(forKey: "deviceId"), !legacy.isEmpty {
            try KeychainStore.saveVerified(Data(legacy.utf8), for: deviceIdTag)
            UserDefaults.standard.removeObject(forKey: "deviceId")
            return legacy
        }
        let generated = ULID.generate()
        try KeychainStore.saveVerified(Data(generated.utf8), for: deviceIdTag)
        return generated
    }

    var publicKeyBase64: String {
        accountKey.publicKey.rawRepresentation.base64EncodedString()
    }

    func sign(_ message: String) throws -> String {
        let signature = try accountKey.signature(for: Data(message.utf8))
        return signature.base64EncodedString()
    }

    // MARK: восстановление

    private static let boundFlag = "accountKeyBound"

    /// Ключ, лежащий в Keychain сейчас. nil — если его ещё нет.
    static func storedAccountKey() -> Curve25519.Signing.PrivateKey? {
        guard let data = KeychainStore.load(accountKeyTag) else { return nil }
        return try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
    }

    /// Привязан ли ключ к аккаунту. Ключ, созданный при первом запуске, ещё ни
    /// к чему не привязан: именно его и должен заменить восстановленный. Если
    /// же человек уже регистрировался или входил, подмена ключа уничтожит
    /// доступ к прошлому аккаунту, и об этом нужно спросить отдельно.
    static var isBoundToAccount: Bool {
        UserDefaults.standard.bool(forKey: boundFlag) || KeychainStore.load("refresh") != nil
    }

    static func markBound() {
        UserDefaults.standard.set(true, forKey: boundFlag)
    }

    /// Ставит ключ аккаунта, полученный из escrow. Вместе с ключом меняется
    /// device id: на сервере устройство привязано к аккаунту, и старый
    /// идентификатор получил бы отказ «device belongs to another account».
    static func installRecoveredKey(seed: Data) throws -> DeviceIdentity {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let changed = storedAccountKey()?.publicKey.rawRepresentation
            != key.publicKey.rawRepresentation
        if changed {
            try KeychainStore.saveVerified(key.rawRepresentation, for: accountKeyTag)
            try KeychainStore.saveVerified(Data(ULID.generate().utf8), for: deviceIdTag)
        }
        markBound()
        return try loadOrCreate()
    }

    /// Новый device id при смене аккаунта на той же установке. Ключ аккаунта
    /// остаётся: он принадлежит установке, а device id сервер привязывает к
    /// одному аккаунту. Без этого вход в другой аккаунт получает
    /// «device belongs to another account» и не может продолжиться.
    static func rotateDeviceId() throws -> DeviceIdentity {
        try KeychainStore.saveVerified(Data(ULID.generate().utf8), for: deviceIdTag)
        return try loadOrCreate()
    }

    /// Server-side certificate message, mirrored from internal/mvp/model.go.
    static func certificateMessage(userId: String, deviceId: String, publicKey: String, issuedAt: String) -> String {
        ["nexus-device-v1", userId, deviceId, publicKey, issuedAt].joined(separator: "|")
    }

    /// Server-side revocation message, mirrored from internal/mvp/auth.go.
    static func revocationMessage(userId: String, deviceId: String, issuedAt: String) -> String {
        APIDevice.revocationMessage(userId: userId, deviceId: deviceId, issuedAt: issuedAt)
    }
}

enum ULID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func generate() -> String {
        var raw = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, raw.count, &raw)
        let ms = UInt64(Date().timeIntervalSince1970 * 1000)
        raw[0] = UInt8((ms >> 40) & 0xFF)
        raw[1] = UInt8((ms >> 32) & 0xFF)
        raw[2] = UInt8((ms >> 24) & 0xFF)
        raw[3] = UInt8((ms >> 16) & 0xFF)
        raw[4] = UInt8((ms >> 8) & 0xFF)
        raw[5] = UInt8(ms & 0xFF)

        var chars = [Character](repeating: "0", count: 26)
        var ts = ms
        for i in stride(from: 9, through: 0, by: -1) {
            chars[i] = alphabet[Int(ts & 31)]
            ts >>= 5
        }
        var hi = UInt64(0)
        for i in 6..<14 { hi = (hi << 8) | UInt64(raw[i]) }
        var lo = (UInt64(raw[14]) << 8) | UInt64(raw[15])
        for i in stride(from: 25, through: 10, by: -1) {
            chars[i] = alphabet[Int(lo & 31)]
            lo = (lo >> 5) | ((hi & 31) << 11)
            hi >>= 5
        }
        return String(chars)
    }
}
