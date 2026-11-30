import Foundation
import SwiftUI
import UIKit
import CryptoKit
import Security

struct AppConfig {
    let baseURL: URL

    static var current: AppConfig {
        let raw = Bundle.main.object(forInfoDictionaryKey: "NEXUS_API_URL") as? String
        if let raw, let url = URL(string: raw), url.scheme != nil, url.host != nil {
            return AppConfig(baseURL: url)
        }
        // The literal fallback is a fixed, valid HTTPS endpoint.
        return AppConfig(baseURL: URL(string: "https://api.nexus.chat")!)
    }
}

enum NexusTheme {
    static let accent = Color(hex: 0x5B7CFA)
    static let background = Color(hex: 0x0B0D12)
    static let surface = Color(hex: 0x151923)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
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
        if status != errSecSuccess { throw NSError(domain: "keychain", code: Int(status)) }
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

struct DeviceIdentity {
    let deviceId: String
    let accountKey: Curve25519.Signing.PrivateKey

    static func loadOrCreate() -> DeviceIdentity {
        let accountKey: Curve25519.Signing.PrivateKey
        if let data = KeychainStore.load("accountKey"),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) {
            accountKey = key
        } else {
            let key = Curve25519.Signing.PrivateKey()
            try? KeychainStore.save(key.rawRepresentation, for: "accountKey")
            accountKey = key
        }
        let deviceId: String
        if let saved = UserDefaults.standard.string(forKey: "deviceId") {
            deviceId = saved
        } else {
            deviceId = ULID.generate()
            UserDefaults.standard.set(deviceId, forKey: "deviceId")
        }
        return DeviceIdentity(deviceId: deviceId, accountKey: accountKey)
    }

    var publicKeyBase64: String {
        accountKey.publicKey.rawRepresentation.base64EncodedString()
    }

    func sign(_ message: String) -> String {
        let signature = try! accountKey.signature(for: Data(message.utf8))
        return signature.base64EncodedString()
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
