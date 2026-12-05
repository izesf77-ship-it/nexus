//
//  MediaCipher.swift
//  NEXUS
//
//  Файл шифруется до загрузки, потоково: AES-256-GCM по мегабайтным блокам.
//  Формат — NXMF v1: заголовок, затем блоки «длина + nonce+ciphertext+tag».
//  Ключ и префикс nonce едут в MLS-конверте, сервер не может открыть ни один
//  блок. Привязка к mediaId через AAD не даёт подменить блоб от другого файла.
//

import Foundation
import CryptoKit
import Security
import UIKit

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
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    static func randomNoncePrefix() -> Data {
        var bytes = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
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

        let symmetricKey = SymmetricKey(data: keyData)
        let aad = additionalData(mediaId: mediaId)
        for index in 0..<count {
            let plain = try readExactly(input, min(chunkSize, Int(size) - index * chunkSize))
            guard !plain.isEmpty else { throw NXMediaError.corrupt("файл короче заголовка") }
            let nonce = try makeNonce(prefix: prefix, counter: UInt64(index))
            let sealed = try AES.GCM.seal(plain, using: symmetricKey, nonce: nonce, authenticating: aad)
            guard let combined = sealed.combined else {
                throw NXMediaError.corrupt("AES-GCM не вернул контейнер")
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
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        let symmetricKey = SymmetricKey(data: key)
        let aad = additionalData(mediaId: mediaId)
        for index in 0..<count {
            let lengthBytes = try readExactly(input, 4)
            let length = Int(readUInt32(lengthBytes, at: 0))
            guard length > 16, length <= storedChunk + 64 else {
                throw NXMediaError.corrupt("повреждён блок \(index + 1)")
            }
            let combined = try readExactly(input, length)
            let box = try AES.GCM.SealedBox(combined: combined)
            let expected = nonceBytes(prefix: noncePrefix, counter: UInt64(index))
            let actual = box.nonce.withUnsafeBytes { Data($0) }
            guard actual == expected else {
                throw NXMediaError.corrupt("блок \(index + 1) стоит не на своём месте")
            }
            let plain = try AES.GCM.open(box, using: symmetricKey, authenticating: aad)
            try output.write(contentsOf: plain)
            progress?(Double(index + 1) / Double(count))
        }
        try output.synchronize()
    }

    static func sha256(fileAt url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return Data(hasher.finalize())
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

    private static func makeNonce(prefix: Data, counter: UInt64) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: nonceBytes(prefix: prefix, counter: counter))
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

// MARK: - Миниатюры

enum NXThumbnail {
    /// A small JPEG for the bubble. The cap is a protocol requirement, not a
    /// cosmetic one: the descriptor must fit in one MLS envelope.
    static func jpeg(from image: UIImage,
                     maxDimension: CGFloat = 320,
                     limit: Int = NXMediaLimits.thumbnailBytes) -> Data? {
        var dimension = maxDimension
        var best: Data?
        for _ in 0..<3 {
            let resized = scaled(image, maxDimension: dimension)
            for quality in [0.7, 0.55, 0.4, 0.28] as [CGFloat] {
                guard let data = resized.jpegData(compressionQuality: quality) else { continue }
                if best == nil || data.count < (best?.count ?? .max) { best = data }
                if data.count <= limit { return data }
            }
            dimension *= 0.72
        }
        return best
    }

    static func square(_ image: UIImage, side: CGFloat = 320) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let scale = max(side / max(image.size.width, 1), side / max(image.size.height, 1))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let origin = CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2)
            image.draw(in: CGRect(origin: origin, size: size))
        }
    }

    static func scaled(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: floor(image.size.width * scale),
                            height: floor(image.size.height * scale))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
