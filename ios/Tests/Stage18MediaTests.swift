//
//  Stage18MediaTests.swift
//  NexusTests
//
//  Регрессия Stage 18: документы из Files не должны молча теряться при
//  импорте, а attachment_id должен переживать кодирование MLS-платежа.
//

import XCTest
@testable import Nexus

final class Stage18MediaTests: XCTestCase {

    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stage18-media-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testEveryCommonDocumentKindIsImportedAsADocument() throws {
        let cases: [(String, String)] = [
            ("pdf", "application/pdf"),
            ("txt", "text/plain"),
            ("zip", "application/zip"),
            ("docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document"),
            ("jpg", "image/jpeg"),
            ("png", "image/png"),
            ("mp4", "video/mp4"),
        ]
        for (ext, expectedMIME) in cases {
            let source = directory.appendingPathComponent("sample.\(ext)")
            let bytes = Data([0x01, 0x02, 0x03, 0x04, 0xFF])
            try bytes.write(to: source)
            guard let draft = MediaImport.document(from: source) else {
                XCTFail("\(ext): document import returned nil")
                continue
            }
            defer { try? FileManager.default.removeItem(at: draft.localURL) }
            XCTAssertEqual(draft.kind, .document, "\(ext): kind")
            XCTAssertEqual(draft.name, "sample.\(ext)", "\(ext): original name")
            XCTAssertEqual(draft.mime, expectedMIME, "\(ext): MIME")
            XCTAssertEqual(draft.localURL.pathExtension, ext, "\(ext): extension")
            XCTAssertEqual(try Data(contentsOf: draft.localURL), bytes, "\(ext): bytes")
        }
    }

    func testMissingDocumentDoesNotCreateEmptyDraft() {
        let missing = directory.appendingPathComponent("gone.pdf")
        XCTAssertNil(MediaImport.document(from: missing))
    }

    func testDocumentAttachmentIdSurvivesMessagePayloadEncoding() throws {
        let media = NXMedia(mediaId: "media-1",
                            attachmentId: "attachment-1",
                            kind: .document,
                            name: "contract.pdf",
                            mime: "application/pdf",
                            size: 4096,
                            key: Data(repeating: 0x11, count: 32),
                            noncePrefix: Data([0x22, 0x23, 0x24, 0x25]),
                            cipherSHA256: Data(repeating: 0x33, count: 32))
        let payload = NXMessagePayload(v: 2, text: nil, media: media.wire)
        let encoded = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(NXMessagePayload.self, from: encoded)
        XCTAssertEqual(decoded.media?.attachment, "attachment-1")
        XCTAssertEqual(decoded.media?.kind, .document)
        XCTAssertEqual(decoded.media?.name, "contract.pdf")
        XCTAssertEqual(decoded.media?.mime, "application/pdf")
        XCTAssertEqual(decoded.media?.sha256, media.cipherSHA256)
    }
}

extension Stage18MediaTests {
    func testReadMultipleFilesWithOriginalNamesAndCancelReview() throws {
        let first = directory.appendingPathComponent("Маршрут встречи.txt")
        let second = directory.appendingPathComponent("Без расширения")
        try Data("Проверка".utf8).write(to: first)
        try Data([1, 0, 4]).write(to: second)
        var batch: NXAttachmentBatch? = try MediaImport.documents([first, second]).get()
        let paths = try XCTUnwrap(batch?.drafts.map { $0.localURL })
        XCTAssertEqual(batch?.drafts.map { $0.name }, [first.lastPathComponent, second.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: paths[1]), Data([1, 0, 4]))
        batch = nil
        for path in paths { XCTAssertFalse(FileManager.default.fileExists(atPath: path.path)) }
        for path in [first, second] { XCTAssertTrue(FileManager.default.fileExists(atPath: path.path)) }
    }

    func testNoPartialBatchForEmptyOrUnreadableFiles() throws {
        let source = directory.appendingPathComponent("photo.jpg")
        let empty = directory.appendingPathComponent("empty.pdf")
        try Data([1, 2, 3]).write(to: source)
        try Data().write(to: empty)
        XCTAssertThrowsError(try MediaImport.documents([source, empty]).get())
        XCTAssertThrowsError(try MediaImport.documents([source, directory]).get())
        XCTAssertThrowsError(try MediaImport.documents([source, directory.appendingPathComponent("missing")]).get())
    }

    func testSelectionOrderAndOwnershipAfterSend() throws {
        let urls = (0..<3).map { directory.appendingPathComponent("файл-\($0).txt") }
        for source in urls { try Data([9]).write(to: source) }
        var batch: NXAttachmentBatch? = try MediaImport.documents(urls).get()
        let omitted = try XCTUnwrap(batch?.drafts[1].localURL)
        let picked = try XCTUnwrap(batch?.take([2, 0, 2]))
        defer { for item in picked { MediaOutbox.remove(item.localURL.path) } }
        XCTAssertEqual(picked.map { $0.name }, ["файл-2.txt", "файл-0.txt"])
        XCTAssertTrue(batch?.take([1]).isEmpty == true)
        batch = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: omitted.path))
        for item in picked { XCTAssertTrue(FileManager.default.fileExists(atPath: item.localURL.path)) }
    }

    func testCaptionAndPhotoShareOneMessage() throws {
        let media = NXMedia(mediaId: "img", attachmentId: "photo-1", kind: .photo,
                            name: "photo.jpg", mime: "image/jpeg", size: 212)
        let payload = NXMessagePayload(v: 2, text: "До встречи! ☀️", media: media.wire)
        let copy = try JSONDecoder().decode(NXMessagePayload.self, from: JSONEncoder().encode(payload))
        XCTAssertEqual(copy.media?.kind, .photo)
        XCTAssertEqual(copy.media?.attachment, "photo-1")
        XCTAssertEqual(copy.text, "До встречи! ☀️")
    }
}
