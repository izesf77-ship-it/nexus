import Foundation
import XCTest
@testable import Nexus

final class MediaPrivacyTests: XCTestCase {
    // Same public fixture as desktop/tests/core.test.cjs. No user data or
    // persistent keys. Verify exact bytes in both directions on both backends.
    func testDesktopAttachmentInterop() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("plain")
        let upload = root.appendingPathComponent("upload")
        let received = root.appendingPathComponent("received")
        let content = Data("hello, NXMF".utf8)
        let key = Data(repeating: 0x11, count: 32)
        let prefix = Data([1, 2, 3, 4])
        let desktop = try XCTUnwrap(Data(base64Encoded: "TlhNRgEAEAAAAAAAAQAAACcBAgMEAAAAAAAAAAAkyPM8rMGVlhBHLZ8J2H14YRxSopuueHz85nk="))
        try content.write(to: source)
        let result = try NXMediaCipher.encrypt(fileAt: source, mediaId: "fixture-id", to: upload,
                                               key: key, noncePrefix: prefix)
        XCTAssertEqual(try Data(contentsOf: upload), desktop)
        XCTAssertEqual(result.sha256.base64EncodedString(), "Bpngx5jPnT0BdYDqZ4xYPlqzWrHQfW3SUCx82EiQJw8=")
        try desktop.write(to: upload)
        try NXMediaCipher.decrypt(fileAt: upload, mediaId: "fixture-id", key: key,
                                  noncePrefix: prefix, to: received)
        XCTAssertEqual(try Data(contentsOf: received), content)
    }

    func testUploadReceiptChecksContainerAndPreservesOriginalLength() throws {
        let hash = Data(repeating: 3, count: 32)
        var file = NXMedia(mediaId: "test-id", kind: .document, name: "test.txt",
                           mime: "text/plain", size: 11, cipherSHA256: hash)
        let digest = hash.base64EncodedString()
        XCTAssertThrowsError(try file.completeAttachment(id: "attachment", storedBytes: 11,
                                                        storedDigest: digest, encryptedBytes: 56))
        XCTAssertThrowsError(try file.completeAttachment(id: "attachment", storedBytes: 56,
                                                        storedDigest: "invalid", encryptedBytes: 56))
        XCTAssertNil(file.attachmentId)
        for _ in 0..<2 {
            try file.completeAttachment(id: "attachment", storedBytes: 56, storedDigest: digest,
                                        encryptedBytes: 56)
            XCTAssertEqual(file.wire.attachment, "attachment")
            XCTAssertEqual(file.wire.size, 11)
        }
    }

    func testCacheNamesSeparateAttachmentsAndRejectPaths() throws {
        var media = NXMedia(mediaId: "media-123", kind: .document, name: "test.txt",
                            mime: "text/plain", size: 23, cipherSHA256: Data(repeating: 1, count: 32))
        let first = try XCTUnwrap(media.cacheName)
        XCTAssertFalse(first.contains("/"))
        media.cipherSHA256 = Data(repeating: 255, count: 32)
        XCTAssertNotEqual(first, media.cacheName)
        XCTAssertFalse(try XCTUnwrap(media.cacheName).contains("/"))
        for name in ["", ".", "..", "one/two", "one\\two", String(repeating: "a", count: 129)] {
            media.mediaId = name
            XCTAssertNil(media.cacheName)
        }
    }

    func testInterruptedMediaDoesNotLeavePartialPlaintext() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let sealed = root.appendingPathComponent("upload")
        let staging = root.appendingPathComponent("staging")
        let bytes = Data(repeating: 42, count: NXMediaCipher.chunkSize + 133)
        try bytes.write(to: source)
        let result = try NXMediaCipher.encrypt(fileAt: source, mediaId: "test", to: sealed)
        func openMedia() throws {
            try NXMediaCipher.decrypt(fileAt: sealed, mediaId: "test", key: result.key,
                                      noncePrefix: result.noncePrefix, to: staging)
        }
        let complete = try Data(contentsOf: sealed)
        try openMedia()
        XCTAssertEqual(try Data(contentsOf: staging), bytes)
        try fm.removeItem(at: staging)
        for incomplete in [Data(complete.dropLast()), complete + Data([1])] {
            try incomplete.write(to: sealed)
            XCTAssertThrowsError(try openMedia())
            XCTAssertFalse(fm.fileExists(atPath: staging.path))
        }
    }

    func testMediaCipherRoundTripAndDeterministicResume() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let plainURL = directory.appendingPathComponent("plain.bin")
        let length: Int = 2 * 1024 * 1024 + 321
        var plain = Data(capacity: length)
        for index in 0..<length {
            plain.append(UInt8(index % 251))
        }
        try plain.write(to: plainURL)

        let key = NXMediaCipher.randomKey()
        let prefix = NXMediaCipher.randomNoncePrefix()
        let first = directory.appendingPathComponent("first.nxmf")
        let second = directory.appendingPathComponent("second.nxmf")
        let result = try NXMediaCipher.encrypt(fileAt: plainURL, mediaId: "m-1", to: first,
                                               key: key, noncePrefix: prefix)
        let repeated = try NXMediaCipher.encrypt(fileAt: plainURL, mediaId: "m-1", to: second,
                                                 key: key, noncePrefix: prefix)
        XCTAssertEqual(result.sha256, repeated.sha256,
                       "повторное шифрование тем же ключом должно совпадать: на этом держится resume")
        XCTAssertEqual(result.plaintextSize, Int64(plain.count))

        let output = directory.appendingPathComponent("output.bin")
        try NXMediaCipher.decrypt(fileAt: first, mediaId: "m-1", key: key,
                                  noncePrefix: prefix, to: output)
        XCTAssertEqual(try Data(contentsOf: output), plain)

        XCTAssertThrowsError(try NXMediaCipher.decrypt(fileAt: first, mediaId: "m-2", key: key,
                                                       noncePrefix: prefix, to: output),
                             "AAD привязывает блоки к mediaId")
    }
}
