//
//  CryptoKitPrimitives.swift
//  Nexus
//
//  iOS-реализация CryptoPrimitives. Тонкая обёртка: никакой логики формата,
//  только вызовы CryptoKit, чтобы поведение iOS осталось ровно тем же, что до
//  вынесения общего слоя.
//

import Foundation
import CryptoKit

struct CryptoKitPrimitives: CryptoPrimitives {
    func hkdfSHA256(ikm: Data, salt: Data, info: Data, count: Int) -> Data? {
        guard count > 0, count <= 8160 else { return nil }
        let derived = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm),
                                             salt: salt,
                                             info: info,
                                             outputByteCount: count)
        return derived.withUnsafeBytes { Data($0) }
    }

    func sha256(_ data: Data) -> Data? {
        Data(SHA256.hash(data: data))
    }

    func ed25519PublicKey(seed: Data) -> Data? {
        guard seed.count == 32,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        else { return nil }
        return key.publicKey.rawRepresentation
    }

    func ed25519Sign(seed: Data, message: Data) -> Data? {
        guard seed.count == 32,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
              let signature = try? key.signature(for: message)
        else { return nil }
        return signature
    }

    func chachaSeal(key: Data, nonce: Data, aad: Data, plaintext: Data) -> Data? {
        guard let symmetric = try? SymmetricKey(data: key),
              let box = try? ChaChaPoly.seal(plaintext,
                                             using: symmetric,
                                             nonce: try ChaChaPoly.Nonce(data: nonce),
                                             authenticating: aad)
        else { return nil }
        var blob = box.ciphertext
        blob.append(box.tag)
        return blob
    }

    func chachaOpen(key: Data, nonce: Data, aad: Data, sealed: Data) -> Data? {
        guard sealed.count > 16,
              let symmetric = try? SymmetricKey(data: key),
              let box = try? ChaChaPoly.SealedBox(nonce: try ChaChaPoly.Nonce(data: nonce),
                                                  ciphertext: sealed.prefix(sealed.count - 16),
                                                  tag: sealed.suffix(16))
        else { return nil }
        return try? ChaChaPoly.open(box, using: symmetric, authenticating: aad)
    }
}
