//
//  RustPrimitives.swift
//  NexusAndroid
//
//  Android-реализация CryptoPrimitives поверх C ABI Rust-ядра. CryptoKit здесь
//  нет, поэтому Ed25519, HKDF, SHA-256 и ChaCha20-Poly1305 приходят из того же
//  крейта, что делает MLS. Это не «похожая криптография», а буквально те же
//  байты: crates/nexus-crypto/tests/platform_crypto.rs сверяет их с векторами
//  RFC 8032 / RFC 5869 / RFC 8439, а iOS получает те же значения из CryptoKit.
//

import Foundation
import NexusCore
import NexusCryptoBridge

struct RustPrimitives: CryptoPrimitives {
    func hkdfSHA256(ikm: Data, salt: Data, info: Data, count: Int) -> Data? {
        guard count > 0, count <= 8160 else { return nil }
        var out = NexusBuf(ptr: nil, len: 0)
        let status = ikm.withUnsafeBytes { ikmRaw in
            salt.withUnsafeBytes { saltRaw in
                info.withUnsafeBytes { infoRaw in
                    nexus_hkdf_sha256(ikmRaw.bindMemory(to: UInt8.self).baseAddress, ikm.count,
                                      saltRaw.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                      infoRaw.bindMemory(to: UInt8.self).baseAddress, info.count,
                                      count, &out)
                }
            }
        }
        guard status == 0, let ptr = out.ptr else { return nil }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
    }

    func sha256(_ data: Data) -> Data? {
        var out = NexusBuf(ptr: nil, len: 0)
        let status = data.withUnsafeBytes { raw in
            nexus_sha256(raw.bindMemory(to: UInt8.self).baseAddress, data.count, &out)
        }
        guard status == 0, let ptr = out.ptr else { return nil }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
    }

    func ed25519PublicKey(seed: Data) -> Data? {
        guard seed.count == 32 else { return nil }
        var out = NexusBuf(ptr: nil, len: 0)
        let status = seed.withUnsafeBytes { raw in
            nexus_ed25519_public(raw.bindMemory(to: UInt8.self).baseAddress, seed.count, &out)
        }
        guard status == 0, let ptr = out.ptr else { return nil }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
    }

    func ed25519Sign(seed: Data, message: Data) -> Data? {
        guard seed.count == 32 else { return nil }
        var out = NexusBuf(ptr: nil, len: 0)
        let status = seed.withUnsafeBytes { seedRaw in
            message.withUnsafeBytes { msgRaw in
                nexus_ed25519_sign(seedRaw.bindMemory(to: UInt8.self).baseAddress, seed.count,
                                   msgRaw.bindMemory(to: UInt8.self).baseAddress, message.count,
                                   &out)
            }
        }
        guard status == 0, let ptr = out.ptr else { return nil }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
    }

    func chachaSeal(key: Data, nonce: Data, aad: Data, plaintext: Data) -> Data? {
        guard key.count == 32, nonce.count == 12 else { return nil }
        var out = NexusBuf(ptr: nil, len: 0)
        let status = key.withUnsafeBytes { keyRaw in
            nonce.withUnsafeBytes { nonceRaw in
                aad.withUnsafeBytes { aadRaw in
                    plaintext.withUnsafeBytes { textRaw in
                        nexus_chacha20poly1305_seal(
                            keyRaw.bindMemory(to: UInt8.self).baseAddress, key.count,
                            nonceRaw.bindMemory(to: UInt8.self).baseAddress, nonce.count,
                            aadRaw.bindMemory(to: UInt8.self).baseAddress, aad.count,
                            textRaw.bindMemory(to: UInt8.self).baseAddress, plaintext.count,
                            &out)
                    }
                }
            }
        }
        guard status == 0, let ptr = out.ptr else { return nil }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
    }

    func chachaOpen(key: Data, nonce: Data, aad: Data, sealed: Data) -> Data? {
        guard key.count == 32, nonce.count == 12, sealed.count > 16 else { return nil }
        var out = NexusBuf(ptr: nil, len: 0)
        let status = key.withUnsafeBytes { keyRaw in
            nonce.withUnsafeBytes { nonceRaw in
                aad.withUnsafeBytes { aadRaw in
                    sealed.withUnsafeBytes { sealedRaw in
                        nexus_chacha20poly1305_open(
                            keyRaw.bindMemory(to: UInt8.self).baseAddress, key.count,
                            nonceRaw.bindMemory(to: UInt8.self).baseAddress, nonce.count,
                            aadRaw.bindMemory(to: UInt8.self).baseAddress, aad.count,
                            sealedRaw.bindMemory(to: UInt8.self).baseAddress, sealed.count,
                            &out)
                    }
                }
            }
        }
        guard status == 0, let ptr = out.ptr else { return nil }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
    }
}
