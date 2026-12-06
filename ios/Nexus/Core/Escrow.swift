//
//  Escrow.swift
//  Nexus
//
//  Запечатанный ключ аккаунта — формат, а не криптография. Один и тот же код
//  собирает и разбирает блоб на iOS и Android; различаются только примитивы,
//  которые приходят через CryptoPrimitives.
//
//  Схема (v1), совпадает с internal/mvp/recovery.go:
//
//      key         = 20 случайных байт, показываются как base32 (32 символа)
//      auth_secret = HKDF-SHA256(key, "nexus-recovery-auth-v1|<username>", "nexus.auth.v1")
//      escrow_key  = HKDF-SHA256(key, salt, "nexus.escrow.v1")
//      escrow      = ChaChaPoly(escrow_key, version ‖ alg ‖ seed(32) ‖ fingerprint(32),
//                               aad: "nexus-escrow-v1|<username>")
//
//  Разные соли и разные info у двух производных значений — не украшение:
//  сервер хранит Argon2id(auth_secret) и не должен уметь вывести из него
//  escrow_key.
//

import Foundation

enum EscrowScheme {
    static let version = 1
    static let kdf = "hkdf-sha256"
    static let cipher = "chacha20poly1305"
    /// Имя схемы в запросе регистрации, а не параметр KDF.
    static let registrationScheme = "hkdf-v1"

    static let seedAlgorithm: UInt8 = 1
    static let tagLength = 16
    static let plaintextLength = 66

    static let authInfo = "nexus.auth.v1"
    static let escrowInfo = "nexus.escrow.v1"
    static let authSaltPrefix = "nexus-recovery-auth-v1|"
    static let escrowAADPrefix = "nexus-escrow-v1|"
}

enum EscrowError: LocalizedError, Equatable {
    case malformed(String)
    case decryptionFailed
    case fingerprintMismatch

    var errorDescription: String? {
        switch self {
        case .malformed(let detail):
            return "Сервер вернул повреждённое хранилище ключа: \(detail)"
        case .decryptionFailed:
            return "Ключ не подходит к этому аккаунту"
        case .fingerprintMismatch:
            return "Расшифрованный ключ не совпадает с ключом аккаунта"
        }
    }
}

enum Escrow {
    /// Значение, которое уходит на сервер вместо ключа. Имя пользователя
    /// приводится к нижнему регистру: аккаунт один, регистр ввода — нет.
    static func authSecret(key: Data, username: String, crypto: CryptoPrimitives) -> Data? {
        crypto.hkdfSHA256(ikm: key,
                          salt: Data((EscrowScheme.authSaltPrefix + username.lowercased()).utf8),
                          info: Data(EscrowScheme.authInfo.utf8),
                          count: 32)
    }

    static func escrowKey(key: Data, salt: Data, crypto: CryptoPrimitives) -> Data? {
        crypto.hkdfSHA256(ikm: key,
                          salt: salt,
                          info: Data(EscrowScheme.escrowInfo.utf8),
                          count: 32)
    }

    static func aad(username: String) -> Data {
        Data((EscrowScheme.escrowAADPrefix + username.lowercased()).utf8)
    }

    /// Отпечаток ключа аккаунта: SHA-256 публичного ключа. Сервер и клиент
    /// сверяют его до и после расшифровки, чтобы подменённый блоб не превратился
    /// в подписанный чужим ключом сертификат устройства.
    static func fingerprint(seed: Data, crypto: CryptoPrimitives) -> Data? {
        guard let publicKey = crypto.ed25519PublicKey(seed: seed) else { return nil }
        return crypto.sha256(publicKey)
    }

    /// Запечатывает seed ключа аккаунта. Открыть это может только владелец
    /// recovery key: сервер видит лишь base64.
    static func seal(seed: Data,
                     username: String,
                     key: Data,
                     salt: Data,
                     nonce: Data,
                     crypto: CryptoPrimitives) throws -> EscrowPayload {
        guard seed.count == 32 else {
            throw EscrowError.malformed("seed length \(seed.count)")
        }
        guard salt.count == 32, nonce.count == 12 else {
            throw EscrowError.malformed("salt/nonce length")
        }
        guard let fingerprint = fingerprint(seed: seed, crypto: crypto) else {
            throw EscrowError.malformed("ed25519 public key")
        }
        guard let escrowKey = escrowKey(key: key, salt: salt, crypto: crypto) else {
            throw EscrowError.malformed("escrow key")
        }

        var plaintext = Data([UInt8(EscrowScheme.version), EscrowScheme.seedAlgorithm])
        plaintext.append(seed)
        plaintext.append(fingerprint)

        guard let sealed = crypto.chachaSeal(key: escrowKey,
                                             nonce: nonce,
                                             aad: aad(username: username),
                                             plaintext: plaintext) else {
            throw EscrowError.malformed("seal failed")
        }

        return EscrowPayload(
            version: EscrowScheme.version,
            kdf: EscrowScheme.kdf,
            kdfSalt: salt.base64EncodedString(),
            cipher: EscrowScheme.cipher,
            nonce: nonce.base64EncodedString(),
            ciphertext: sealed.base64EncodedString(),
            fingerprint: fingerprint.base64EncodedString()
        )
    }

    /// Возвращает seed ключа аккаунта. Проверки до расшифровки и после неё
    /// обязательны: сервер не должен иметь возможности подсунуть блоб от
    /// другого аккаунта и получить подписанный им сертификат устройства.
    static func open(_ payload: EscrowPayload,
                     username: String,
                     key: Data,
                     crypto: CryptoPrimitives) throws -> Data {
        guard payload.version == EscrowScheme.version else {
            throw EscrowError.malformed("version \(payload.version)")
        }
        guard payload.kdf == EscrowScheme.kdf, payload.cipher == EscrowScheme.cipher else {
            throw EscrowError.malformed("unsupported \(payload.kdf)/\(payload.cipher)")
        }
        guard let salt = Data(base64Encoded: payload.kdfSalt), salt.count >= 16,
              let nonce = Data(base64Encoded: payload.nonce), nonce.count == 12,
              let blob = Data(base64Encoded: payload.ciphertext),
              blob.count > EscrowScheme.tagLength,
              let expectedFingerprint = Data(base64Encoded: payload.fingerprint),
              expectedFingerprint.count == 32,
              let escrowKey = escrowKey(key: key, salt: salt, crypto: crypto)
        else {
            throw EscrowError.malformed("malformed fields")
        }

        guard let plaintext = crypto.chachaOpen(key: escrowKey,
                                                nonce: nonce,
                                                aad: aad(username: username),
                                                sealed: blob) else {
            throw EscrowError.decryptionFailed
        }
        guard plaintext.count == EscrowScheme.plaintextLength,
              plaintext[plaintext.startIndex] == UInt8(EscrowScheme.version),
              plaintext[plaintext.startIndex + 1] == EscrowScheme.seedAlgorithm
        else {
            throw EscrowError.malformed("unexpected plaintext")
        }

        let seed = plaintext.subdata(in: 2..<34)
        let sealedFingerprint = plaintext.subdata(in: 34..<66)
        guard let actual = fingerprint(seed: seed, crypto: crypto),
              actual == sealedFingerprint,
              sealedFingerprint == expectedFingerprint
        else {
            throw EscrowError.fingerprintMismatch
        }
        return seed
    }
}
