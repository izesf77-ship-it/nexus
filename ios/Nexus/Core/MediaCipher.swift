//
//  MediaCipher.swift
//  NEXUS
//
//  Файл шифруется до загрузки, потоково: AES-256-GCM по мегабайтным блокам.
//  Формат — NXMF v1: заголовок, затем блоки «длина + nonce+ciphertext+tag».
//  Ключ и префикс nonce едут в MLS-конверте, сервер не может открыть ни один
//  блок. Привязка к mediaId через AAD не даёт подменить блоб от другого файла.
//
//  Файл общий для iOS и Android. Различается только источник AES-GCM:
//  CryptoKit на Apple, C ABI Rust-ядра на Android (`nexus_aes256gcm_*`).
//  Раскладка одна — `nonce ‖ ciphertext ‖ tag`, как у CryptoKit `combined`.
//  `crates/nexus-crypto/tests/platform_crypto.rs` сверяет Android-примитив
//  с вектором NIST и с этой раскладкой, поэтому файл, запечатанный на iPhone,
//  открывается на Android и наоборот.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import NexusCryptoBridge
#endif

enum NXMediaCipher {
    static let magic = Data([0x4E, 0x58, 0x4D, 0x46]) // "NXMF"
    static let version: UInt8 = 1
    static let chunkSize = 1 << 20

    struct Result: Sendable {
        let key: Data
        let noncePrefix: Data
        let sha256: Data
        let plaintextSize: Int64
        let ciphertextSize: Int64
    }

    static func randomKey() -> Data {
        randomBytes(32)
    }

    static func randomNoncePrefix() -> Data {
        randomBytes(4)
    }

    /// Random bytes for non-media secrets (sticker pack keys/tokens). Uses the
    /// same source as the media key so both platforms share one guarantee.
    static func randomData(_ count: Int) -> Data {
        randomBytes(count)
    }

    /// SHA-256 of an in-memory payload. The media pipeline hashes files; the
    /// sticker sync also needs the hash of a capability token and of a small
    /// manifest so the client can send the server exactly what it will check.
    static func sha256(data: Data) -> Data? {
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: data))
        #else
        var out = NexusBuf(ptr: nil, len: 0)
        let status = data.withUnsafeBytes { raw in
            nexus_sha256(raw.bindMemory(to: UInt8.self).baseAddress, data.count, &out)
        }
        guard status == 0, let ptr = out.ptr else { return nil }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
        #endif
    }

    /// Seals a small in-memory payload: `nonce(12) ‖ ciphertext ‖ tag`.
    /// Used for the sticker pack manifest. The nonce is random and the AAD
    /// binds the ciphertext to one pack id, so a bundle copied to another pack
    /// or another account does not open.
    static func sealData(_ plaintext: Data, key: Data, aad: Data) -> Data? {
        guard key.count == 32, !plaintext.isEmpty, plaintext.count <= 8 * 1024 * 1024 else { return nil }
        let nonce = randomBytes(12)
        guard let combined = sealBlock(key: key, nonce: nonce, aad: aad, plaintext: plaintext) else {
            return nil
        }
        var sealed = nonce
        sealed.append(combined)
        return sealed
    }

    /// Opens a payload sealed by `sealData`. `nil` means wrong key, tampered
    /// bytes or a payload bound to another pack.
    static func openData(_ sealed: Data, key: Data, aad: Data) -> Data? {
        guard key.count == 32, sealed.count > 12 + 16, sealed.count <= 8 * 1024 * 1024 + 64 else { return nil }
        let combined = sealed.dropFirst(12)
        return openBlock(key: key, combined: Data(combined), aad: aad)
    }

    private static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: count)
        for index in 0..<count {
            bytes[index] = UInt8.random(in: 0...255, using: &generator)
        }
        return Data(bytes)
    }

    /// Encrypts `source` into `destination`. Passing the same key, prefix and
    /// file bytes produces the same ciphertext, which is what makes a retry
    /// able to reuse chunks the server already has.
    static func encrypt(fileAt source: URL,
                        mediaId: String,
                        to destination: URL,
                        key: Data? = nil,
                        noncePrefix: Data? = nil,
                        progress: ((Double) -> Void)? = nil) throws -> Result {
        let keyData = key ?? randomKey()
        let prefix = noncePrefix ?? randomNoncePrefix()
        guard keyData.count == 32 else { throw NXMediaError.corrupt("ключ должен быть 32 байта") }
        guard prefix.count == 4 else { throw NXMediaError.corrupt("префикс nonce должен быть 4 байта") }

        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw NXMediaError.emptyFile }
        let count = Int((size + Int64(chunkSize) - 1) / Int64(chunkSize))
        guard count > 0, count <= Int(UInt32.max) else { throw NXMediaError.tooLarge }

        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw NXMediaError.corrupt("не удалось создать временный файл")
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        var header = magic
        header.append(version)
        header.append(contentsOf: beBytes(UInt32(chunkSize)))
        header.append(contentsOf: beBytes(UInt32(count)))
        try output.write(contentsOf: header)

        let aad = additionalData(mediaId: mediaId)
        for index in 0..<count {
            let plain = try readExactly(input, min(chunkSize, Int(size) - index * chunkSize))
            guard !plain.isEmpty else { throw NXMediaError.corrupt("файл короче заголовка") }
            let nonce = nonceBytes(prefix: prefix, counter: UInt64(index))
            guard let combined = sealBlock(key: keyData, nonce: nonce, aad: aad, plaintext: plain) else {
                throw NXMediaError.corrupt("AES-GCM не запечатал блок \(index + 1)")
            }
            var frame = beBytes(UInt32(combined.count))
            frame.append(combined)
            try output.write(contentsOf: frame)
            progress?(Double(index + 1) / Double(count))
        }
        try output.synchronize()

        let digest = try sha256(fileAt: destination)
        let cipherSize = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return Result(key: keyData, noncePrefix: prefix, sha256: digest,
                      plaintextSize: size, ciphertextSize: cipherSize)
    }

    static func decrypt(fileAt source: URL,
                        mediaId: String,
                        key: Data,
                        noncePrefix: Data,
                        to destination: URL,
                        progress: ((Double) -> Void)? = nil) throws {
        guard key.count == 32 else { throw NXMediaError.corrupt("ключ должен быть 32 байта") }
        guard noncePrefix.count == 4 else { throw NXMediaError.corrupt("префикс nonce должен быть 4 байта") }

        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let header = try readExactly(input, 13)
        guard header.prefix(4) == magic else { throw NXMediaError.corrupt("это не файл NEXUS") }
        guard header[4] == version else { throw NXMediaError.corrupt("неизвестная версия формата") }
        let storedChunk = Int(readUInt32(header, at: 5))
        let count = Int(readUInt32(header, at: 9))
        guard storedChunk >= 64 * 1024, storedChunk <= 8 * 1024 * 1024 else {
            throw NXMediaError.corrupt("недопустимый размер блока")
        }
        guard count > 0, count <= 1_000_000 else { throw NXMediaError.corrupt("недопустимое число блоков") }

        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw NXMediaError.corrupt("не удалось создать файл")
        }
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: destination) } }
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen],
                                              ofItemAtPath: destination.path)
        #endif
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        let aad = additionalData(mediaId: mediaId)
        for index in 0..<count {
            let lengthBytes = try readExactly(input, 4)
            let length = Int(readUInt32(lengthBytes, at: 0))
            guard length > 16, length <= storedChunk + 64 else {
                throw NXMediaError.corrupt("повреждён блок \(index + 1)")
            }
            let combined = try readExactly(input, length)
            let expected = nonceBytes(prefix: noncePrefix, counter: UInt64(index))
            guard combined.prefix(12) == expected else {
                throw NXMediaError.corrupt("блок \(index + 1) стоит не на своём месте")
            }
            guard let plain = openBlock(key: key, combined: combined, aad: aad) else {
                throw NXMediaError.corrupt("блок \(index + 1) не открылся")
            }
            try output.write(contentsOf: plain)
            progress?(Double(index + 1) / Double(count))
        }
        guard (try input.read(upToCount: 1) ?? Data()).isEmpty else {
            throw NXMediaError.corrupt("лишние данные в конце файла")
        }
        try output.synchronize()
        completed = true
    }

    static func sha256(fileAt url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        #if canImport(CryptoKit)
        var hasher = SHA256()
        while true {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return Data(hasher.finalize())
        #else
        var hasher = NexusSha256()
        while true {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { break }
            hasher.update(data)
        }
        return hasher.finalize()
        #endif
    }

    // MARK: - AES-256-GCM

    /// Returns `nonce ‖ ciphertext ‖ tag`, the same layout CryptoKit's
    /// `AES.GCM.SealedBox.combined` uses.
    private static func sealBlock(key: Data, nonce: Data, aad: Data, plaintext: Data) -> Data? {
        #if canImport(CryptoKit)
        let symmetricKey = SymmetricKey(data: key)
        guard let box = try? AES.GCM.seal(plaintext, using: symmetricKey,
                                          nonce: try AES.GCM.Nonce(data: nonce),
                                          authenticating: aad) else { return nil }
        return box.combined
        #else
        var out = NexusBuf(ptr: nil, len: 0)
        let status = key.withUnsafeBytes { keyRaw in
            nonce.withUnsafeBytes { nonceRaw in
                aad.withUnsafeBytes { aadRaw in
                    plaintext.withUnsafeBytes { plainRaw in
                        nexus_aes256gcm_seal(keyRaw.bindMemory(to: UInt8.self).baseAddress, key.count,
                                             nonceRaw.bindMemory(to: UInt8.self).baseAddress, nonce.count,
                                             aadRaw.bindMemory(to: UInt8.self).baseAddress, aad.count,
                                             plainRaw.bindMemory(to: UInt8.self).baseAddress, plaintext.count,
                                             &out)
                    }
                }
            }
        }
        guard status == 0, let ptr = out.ptr else { return nil }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
        #endif
    }

    private static func openBlock(key: Data, combined: Data, aad: Data) -> Data? {
        #if canImport(CryptoKit)
        let symmetricKey = SymmetricKey(data: key)
        guard let box = try? AES.GCM.SealedBox(combined: combined) else { return nil }
        return try? AES.GCM.open(box, using: symmetricKey, authenticating: aad)
        #else
        var out = NexusBuf(ptr: nil, len: 0)
        let status = key.withUnsafeBytes { keyRaw in
            aad.withUnsafeBytes { aadRaw in
                combined.withUnsafeBytes { sealedRaw in
                    nexus_aes256gcm_open(keyRaw.bindMemory(to: UInt8.self).baseAddress, key.count,
                                         aadRaw.bindMemory(to: UInt8.self).baseAddress, aad.count,
                                         sealedRaw.bindMemory(to: UInt8.self).baseAddress, combined.count,
                                         &out)
                }
            }
        }
        guard status == 0, let ptr = out.ptr else { return nil }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
        #endif
    }

    // MARK: - Примитивы

    private static func additionalData(mediaId: String) -> Data {
        Data("nexus-media-v1|\(mediaId)".utf8)
    }

    private static func nonceBytes(prefix: Data, counter: UInt64) -> Data {
        var bytes = prefix
        bytes.append(contentsOf: beBytes(counter))
        return bytes
    }

    private static func beBytes<T: FixedWidthInteger>(_ value: T) -> Data {
        var big = value.bigEndian
        return withUnsafeBytes(of: &big) { Data($0) }
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let bytes = [UInt8](data)
        guard offset + 4 <= bytes.count else { return 0 }
        return (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }

    private static func readExactly(_ handle: FileHandle, _ count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let part = try handle.read(upToCount: count - data.count), !part.isEmpty else {
                throw NXMediaError.corrupt("файл оборван")
            }
            data.append(part)
        }
        return data
    }
}

#if !canImport(CryptoKit)
/// Incremental SHA-256 over the C ABI. The Rust core only exposes a one-shot
/// call, so the buffer grows in 1 MiB steps; a media file is bounded by the
/// upload limits, and this keeps the digest byte-identical to CryptoKit's.
private struct NexusSha256 {
    private var data = Data()

    mutating func update(_ chunk: Data) {
        data.append(chunk)
    }

    mutating func finalize() -> Data {
        var out = NexusBuf(ptr: nil, len: 0)
        let status = data.withUnsafeBytes { raw in
            nexus_sha256(raw.bindMemory(to: UInt8.self).baseAddress, data.count, &out)
        }
        guard status == 0, let ptr = out.ptr else { return Data() }
        defer { nexus_buf_free(out) }
        return Data(bytes: ptr, count: out.len)
    }
}
#endif
