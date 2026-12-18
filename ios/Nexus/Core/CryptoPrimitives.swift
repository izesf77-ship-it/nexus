//
//  CryptoPrimitives.swift
//  Nexus
//
//  Пять примитивов, которых Android не может взять из CryptoKit. Протокол
//  общий; реализации платформенные — CryptoKit на iOS, Rust-ядро на Android
//  (nexus_ed25519_*, nexus_hkdf_sha256, nexus_sha256, nexus_chacha20poly1305_*).
//
//  Зачем шов, а не две реализации рядом: формат escrow и производные ключей
//  описаны один раз в Escrow.swift. Если примитивы разойдутся, разойдётся и
//  формат — а тогда ключ, запечатанный на iPhone, не откроется на Android.
//  Тесты в crates/nexus-crypto/tests/platform_crypto.rs фиксируют, что оба
//  источника дают одинаковые байты на векторах RFC 8032 / RFC 5869 / RFC 8439.
//

import Foundation

protocol CryptoPrimitives {
    /// HKDF-SHA256. `nil`, если длина вывода вне допустимых границ.
    func hkdfSHA256(ikm: Data, salt: Data, info: Data, count: Int) -> Data?

    func sha256(_ data: Data) -> Data?

    /// Публичный ключ Ed25519 для 32-байтового seed.
    func ed25519PublicKey(seed: Data) -> Data?

    /// Подпись Ed25519 (64 байта). Ею подписан сертификат устройства, который
    /// сервер сверяет с ключом аккаунта.
    func ed25519Sign(seed: Data, message: Data) -> Data?

    /// ChaCha20-Poly1305. Возвращает `ciphertext ‖ tag`.
    func chachaSeal(key: Data, nonce: Data, aad: Data, plaintext: Data) -> Data?

    /// Открывает `ciphertext ‖ tag`. `nil` означает «не наш ключ, nonce или
    /// AAD» — вызывающая сторона обязана считать это отказом, а не пустотой.
    func chachaOpen(key: Data, nonce: Data, aad: Data, sealed: Data) -> Data?
}

/// Only for the account's singleton Saved Messages chat. A new device can
/// reopen notes after account recovery, without copying another MLS state.
/// No forward secrecy for these notes against compromise of the account key.
struct SavedHistory {
    private static let magic = Data("NXSV01".utf8)
    private let owner: String
    private let root: Data
    private let primitives: CryptoPrimitives

    init?(seed: Data, owner: String, primitives: CryptoPrimitives) {
        guard seed.count == 32, !owner.isEmpty,
              let root = primitives.hkdfSHA256(ikm: seed, salt: Data(owner.utf8),
                  info: Data("nexus.saved.history.v1".utf8), count: 32) else { return nil }
        self.owner = owner
        self.root = root
        self.primitives = primitives
    }

    private func context(_ id: String) -> Data {
        Self.magic + Data((owner + "|" + id).utf8)
    }

    func seal(_ data: Data, chatID: String) -> Data? {
        guard !chatID.isEmpty else { return nil }
        var rng = SystemRandomNumberGenerator()
        let nonce = Data((0..<12).map { _ in UInt8.random(in: 0...255, using: &rng) })
        guard let body = primitives.chachaSeal(key: root, nonce: nonce, aad: context(chatID),
                                                plaintext: data) else { return nil }
        return Self.magic + nonce + body
    }

    static func recognizes(_ data: Data) -> Bool { data.starts(with: magic) }

    func open(_ data: Data, chatID: String, sender: String) -> Data? {
        guard !chatID.isEmpty, sender == owner, Self.recognizes(data),
              data.count >= Self.magic.count + 28 else { return nil }
        let bytes = data.dropFirst(Self.magic.count)
        return primitives.chachaOpen(key: root, nonce: Data(bytes.prefix(12)),
            aad: context(chatID), sealed: Data(bytes.dropFirst(12)))
    }
}
