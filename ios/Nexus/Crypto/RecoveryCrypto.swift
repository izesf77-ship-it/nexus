//
//  RecoveryCrypto.swift
//  NEXUS
//
//  Ключ восстановления рождается на устройстве и здесь же остаётся: сервер
//  получает только производное значение для проверки и запечатанный ключ
//  аккаунта, который он не может открыть.
//
//  Сам формат блоба и производные описаны один раз в Core/Escrow.swift и
//  Core/RecoveryKey.swift — этот файл только подставляет примитивы CryptoKit.
//  Android подставляет те же примитивы из Rust-ядра, поэтому ключ, запечатанный
//  на iPhone, открывается на Android и наоборот.
//

import Foundation
import CryptoKit

/// Форма совпадает с escrowPayload в internal/mvp/recovery.go.
enum RecoveryCrypto {
    static let scheme = EscrowScheme.registrationScheme

    private static var crypto: CryptoPrimitives { CryptoKitPrimitives() }

    /// Значение, которое уходит на сервер вместо ключа. Сервер хранит только
    /// его Argon2id-хеш, поэтому ни база, ни логи не содержат ничего, из чего
    /// можно получить сам ключ.
    static func authSecret(for key: RecoveryKey, username: String) -> Data {
        Escrow.authSecret(key: key.raw, username: username, crypto: crypto) ?? Data()
    }

    /// Запечатывает seed ключа аккаунта случайными солью и nonce.
    static func seal(seed: Data, username: String, key: RecoveryKey) throws -> EscrowPayload {
        try seal(seed: seed, username: username, key: key,
                 salt: randomBytes(32), nonce: randomBytes(12))
    }

    /// Та же операция с заданными солью и nonce. Нужна тесту на совместимость
    /// с серверной реализацией: случайные значения делают такой тест
    /// невоспроизводимым.
    static func seal(seed: Data, username: String, key: RecoveryKey,
                     salt: Data, nonce: Data) throws -> EscrowPayload {
        try Escrow.seal(seed: seed, username: username, key: key.raw,
                        salt: salt, nonce: nonce, crypto: crypto)
    }

    /// Возвращает seed ключа аккаунта.
    static func open(_ payload: EscrowPayload, username: String, key: RecoveryKey) throws -> Data {
        try Escrow.open(payload, username: username, key: key.raw, crypto: crypto)
    }

    private static func randomBytes(_ count: Int) -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        // Случайная соль — не секрет, но предсказуемая соль ломает escrow,
        // поэтому падать здесь безопаснее, чем продолжать с нулями.
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return bytes
    }
}
