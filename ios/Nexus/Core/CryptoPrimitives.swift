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
