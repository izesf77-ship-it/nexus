//
//  KeychainSecretStore.swift
//  Nexus
//
//  iOS-реализация SecretStore: Keychain + SecRandomCopyBytes.
//

import Foundation
import Security

struct KeychainSecretStore: SecretStore {
    func load(_ name: String) -> Data? {
        KeychainStore.load(name)
    }

    func saveVerified(_ data: Data, for name: String) throws {
        do {
            try KeychainStore.saveVerified(data, for: name)
        } catch {
            throw CryptoError.keychain(error.localizedDescription)
        }
    }

    func delete(_ name: String) {
        KeychainStore.delete(name)
    }

    func random(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else {
            throw CryptoError.keychain("SecRandomCopyBytes OSStatus \(status)")
        }
        return bytes
    }
}
