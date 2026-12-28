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

    @MainActor func testResumeAfterAnInterruptedUpload() async throws {
        let open = UploadState(uploadId: "a", status: "open", size: 90, chunkSize: 64,
                               totalChunks: 2, receivedChunks: [1], mime: "binary", kind: "file")
        let current = try await UploadState.resumable(id: "a", bytes: 90, chunkSize: 64, count: 2) { open }
        XCTAssertEqual(current?.receivedChunks, [1])
        let missing = try await UploadState.resumable(id: "a", bytes: 90, chunkSize: 64, count: 2) {
            throw APIError(code: "not_found", detail: nil)
        }
        XCTAssertNil(missing)
        do {
            _ = try await UploadState.resumable(id: "a", bytes: 90, chunkSize: 64, count: 2) {
                throw URLError(.timedOut)
            }
            XCTFail("Timeout must not discard a resumable upload")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        do {
            _ = try await UploadState.resumable(id: "b", bytes: 90, chunkSize: 64, count: 2) { open }
            XCTFail("An unrelated upload cannot provide the chunk list")
        } catch NXMediaError.hashMismatch {}
    }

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
