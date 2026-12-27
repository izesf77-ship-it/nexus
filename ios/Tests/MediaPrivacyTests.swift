import Foundation
import XCTest
@testable import Nexus

final class MediaPrivacyTests: XCTestCase {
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
}
