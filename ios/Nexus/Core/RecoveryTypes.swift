//
//  RecoveryTypes.swift
//  NEXUS
//
//  Проводные типы восстановления аккаунта. Отдельно от RecoveryCrypto.swift,
//  потому что сама криптография — это CryptoKit, которого на Android нет, а
//  эти структуры нужны общему клиенту API.
//

import Foundation

struct EscrowPayload: Codable, Equatable {
    let version: Int
    let kdf: String
    let kdfSalt: String
    let cipher: String
    let nonce: String
    let ciphertext: String
    let fingerprint: String

    enum CodingKeys: String, CodingKey {
        case version, kdf, cipher, nonce, ciphertext, fingerprint
        case kdfSalt = "kdf_salt"
    }
}

/// То, что клиент отправляет при регистрации: производный секрет и блоб.
struct RecoveryRegistration: Encodable {
    let scheme: String
    let authSecret: String
    let escrow: EscrowPayload

    enum CodingKeys: String, CodingKey {
        case scheme, escrow
        case authSecret = "auth_secret"
    }
}

// MARK: - Криптография
