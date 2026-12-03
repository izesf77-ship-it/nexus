//
//  RecoveryCrypto.swift
//  NEXUS
//
//  Ключ восстановления рождается на устройстве и здесь же остаётся: сервер
//  получает только производное значение для проверки и запечатанный ключ
//  аккаунта, который он не может открыть.
//
//  Схема (v1):
//
//      key         = 20 случайных байт, показываются как base32 (32 символа)
//      auth_secret = HKDF-SHA256(key, "nexus-recovery-auth-v1|<username>", "nexus.auth.v1")
//      escrow_key  = HKDF-SHA256(key, salt, "nexus.escrow.v1")
//      escrow      = ChaChaPoly(escrow_key, seed(32) ‖ fingerprint(32),
//                               aad: "nexus-escrow-v1|<username>")
//
//  Разные соли и разные info у двух производных значений — это не украшение:
//  сервер хранит Argon2id(auth_secret) и не должен уметь вывести из него
//  escrow_key. HKDF в обратную сторону не работает, поэтому даже при утечке
//  базы расшифровать блоб нельзя, не зная самого ключа.
//

import Foundation
import CryptoKit
import Security

// MARK: - Ошибки

enum RecoveryKeyError: LocalizedError, Equatable {
    case malformedKey
    case invalidEscrow(String)
    case decryptionFailed
    case fingerprintMismatch

    var errorDescription: String? {
        switch self {
        case .malformedKey:
            return "Ключ состоит из 32 символов: латинские буквы и цифры 2–7"
        case .invalidEscrow(let detail):
            return "Сервер вернул повреждённое хранилище ключа: \(detail)"
        case .decryptionFailed:
            return "Ключ не подходит к этому аккаунту"
        case .fingerprintMismatch:
            return "Расшифрованный ключ не совпадает с ключом аккаунта"
        }
    }
}

// MARK: - Ключ

/// Ключ восстановления: 20 байт энтропии и их текстовое представление.
/// Base32 без padding — ровно 32 символа, по 4 в группе, без символов, которые
/// легко перепутать при чтении вслух.
struct RecoveryKey: Equatable {
    static let rawByteCount = 20
    static let textLength = 32

    private static let alphabet: [Character] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    let text: String
    let raw: Data

    /// Группы по четыре символа — так ключ читается и диктуется.
    var grouped: String {
        stride(from: 0, to: text.count, by: 4).map { offset in
            let start = text.index(text.startIndex, offsetBy: offset)
            let end = text.index(start, offsetBy: min(4, text.count - offset))
            return String(text[start..<end])
        }.joined(separator: " ")
    }

    static func generate() -> RecoveryKey {
        var bytes = [UInt8](repeating: 0, count: rawByteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let raw = Data(bytes)
        return RecoveryKey(text: encode(raw), raw: raw)
    }

    /// Разбирает то, что человек ввёл или вставил. Пробелы и дефисы — это
    /// форматирование, а не данные; 0 и 1 в алфавите не встречаются, поэтому
    /// их можно честно считать опечатками вместо O и I.
    static func parse(_ input: String) -> RecoveryKey? {
        var cleaned = ""
        for character in input.uppercased() {
            switch character {
            case " ", "-", "\n", "\t", "\u{00A0}":
                continue
            case "0":
                cleaned.append("O")
            case "1":
                cleaned.append("I")
            default:
                cleaned.append(character)
            }
        }
        guard cleaned.count == textLength, let raw = decode(cleaned), raw.count == rawByteCount else {
            return nil
        }
        return RecoveryKey(text: cleaned, raw: raw)
    }

    // MARK: base32 (RFC 4648, без padding)

    static func encode(_ data: Data) -> String {
        var output = ""
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                let index = Int((buffer >> UInt32(bits - 5)) & 0x1F)
                output.append(alphabet[index])
                bits -= 5
            }
            buffer = bits > 0 ? buffer & ((1 << UInt32(bits)) - 1) : 0
        }
        if bits > 0 {
            let index = Int((buffer << UInt32(5 - bits)) & 0x1F)
            output.append(alphabet[index])
        }
        return output
    }

    static func decode(_ text: String) -> Data? {
        var output = Data()
        var buffer: UInt32 = 0
        var bits = 0
        for character in text {
            guard let index = alphabet.firstIndex(of: character) else { return nil }
            buffer = (buffer << 5) | UInt32(index)
            bits += 5
            if bits >= 8 {
                output.append(UInt8((buffer >> UInt32(bits - 8)) & 0xFF))
                bits -= 8
            }
            buffer = bits > 0 ? buffer & ((1 << UInt32(bits)) - 1) : 0
        }
        return output
    }
}

// MARK: - Запечатанный ключ аккаунта

/// Форма совпадает с escrowPayload в internal/mvp/recovery.go.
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

enum RecoveryCrypto {
    static let scheme = "hkdf-v1"
    static let escrowVersion = 1
    static let escrowKDF = "hkdf-sha256"
    static let escrowCipher = "chacha20poly1305"

    static let authInfo = "nexus.auth.v1"
    static let escrowInfo = "nexus.escrow.v1"
    static let authSaltPrefix = "nexus-recovery-auth-v1|"
    static let escrowAADPrefix = "nexus-escrow-v1|"

    private static let seedAlgorithm: UInt8 = 1
    private static let tagLength = 16

    /// Значение, которое уходит на сервер вместо ключа. Сервер хранит только
    /// его Argon2id-хеш, поэтому ни база, ни логи не содержат ничего, из чего
    /// можно получить сам ключ.
    static func authSecret(for key: RecoveryKey, username: String) -> Data {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: key.raw),
            salt: Data((authSaltPrefix + username.lowercased()).utf8),
            info: Data(authInfo.utf8),
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    static func escrowKey(for key: RecoveryKey, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: key.raw),
            salt: salt,
            info: Data(escrowInfo.utf8),
            outputByteCount: 32
        )
    }

    static func fingerprint(of publicKey: Data) -> Data {
        Data(SHA256.hash(data: publicKey))
    }

    /// Запечатывает seed ключа аккаунта. Открыть это может только тот, у кого
    /// есть recovery key: сервер видит лишь base64.
    static func seal(seed: Data, username: String, key: RecoveryKey) throws -> EscrowPayload {
        try seal(seed: seed, username: username, key: key,
                 salt: randomBytes(32), nonce: randomBytes(12))
    }

    /// Та же операция с заданными солью и nonce. Нужна тесту на совместимость
    /// с серверной реализацией: случайные значения делают такой тест
    /// невоспроизводимым.
    static func seal(seed: Data, username: String, key: RecoveryKey,
                     salt: Data, nonce: Data) throws -> EscrowPayload {
        guard seed.count == 32 else {
            throw RecoveryKeyError.invalidEscrow("seed length \(seed.count)")
        }
        guard salt.count == 32, nonce.count == 12 else {
            throw RecoveryKeyError.invalidEscrow("salt/nonce length")
        }
        let publicKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            .publicKey.rawRepresentation
        let fingerprint = fingerprint(of: publicKey)
        let nonceBytes = nonce

        var plaintext = Data([UInt8(escrowVersion), seedAlgorithm])
        plaintext.append(seed)
        plaintext.append(fingerprint)

        let box = try ChaChaPoly.seal(plaintext,
                                      using: escrowKey(for: key, salt: salt),
                                      nonce: try ChaChaPoly.Nonce(data: nonceBytes),
                                      authenticating: aad(username: username))
        var blob = box.ciphertext
        blob.append(box.tag)

        return EscrowPayload(
            version: escrowVersion,
            kdf: escrowKDF,
            kdfSalt: salt.base64EncodedString(),
            cipher: escrowCipher,
            nonce: nonceBytes.base64EncodedString(),
            ciphertext: blob.base64EncodedString(),
            fingerprint: fingerprint.base64EncodedString()
        )
    }

    /// Возвращает seed ключа аккаунта. Проверки до расшифровки и после неё
    /// обязательны: сервер не должен иметь возможности подсунуть блоб от
    /// другого аккаунта и получить подписанный им сертификат устройства.
    static func open(_ payload: EscrowPayload, username: String, key: RecoveryKey) throws -> Data {
        guard payload.version == escrowVersion else {
            throw RecoveryKeyError.invalidEscrow("version \(payload.version)")
        }
        guard payload.kdf == escrowKDF, payload.cipher == escrowCipher else {
            throw RecoveryKeyError.invalidEscrow("unsupported \(payload.kdf)/\(payload.cipher)")
        }
        guard let salt = Data(base64Encoded: payload.kdfSalt), salt.count >= 16,
              let nonceBytes = Data(base64Encoded: payload.nonce), nonceBytes.count == 12,
              let blob = Data(base64Encoded: payload.ciphertext), blob.count > tagLength,
              let expectedFingerprint = Data(base64Encoded: payload.fingerprint),
              expectedFingerprint.count == 32
        else {
            throw RecoveryKeyError.invalidEscrow("malformed fields")
        }

        let box = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: nonceBytes),
                                           ciphertext: blob.prefix(blob.count - tagLength),
                                           tag: blob.suffix(tagLength))
        let plaintext: Data
        do {
            plaintext = try ChaChaPoly.open(box,
                                            using: escrowKey(for: key, salt: salt),
                                            authenticating: aad(username: username))
        } catch {
            throw RecoveryKeyError.decryptionFailed
        }
        guard plaintext.count == 66,
              plaintext[plaintext.startIndex] == UInt8(escrowVersion),
              plaintext[plaintext.startIndex + 1] == seedAlgorithm
        else {
            throw RecoveryKeyError.invalidEscrow("unexpected plaintext")
        }

        let seed = plaintext.subdata(in: 2..<34)
        let sealedFingerprint = plaintext.subdata(in: 34..<66)
        let publicKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            .publicKey.rawRepresentation
        guard fingerprint(of: publicKey) == sealedFingerprint,
              sealedFingerprint == expectedFingerprint
        else {
            throw RecoveryKeyError.fingerprintMismatch
        }
        return seed
    }

    private static func randomBytes(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else {
            throw RecoveryKeyError.invalidEscrow("random source \(status)")
        }
        return bytes
    }

    private static func aad(username: String) -> Data {
        Data((escrowAADPrefix + username.lowercased()).utf8)
    }
}
