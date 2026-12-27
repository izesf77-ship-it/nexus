import Foundation
import CryptoKit
import XCTest
@testable import Nexus

final class PrivateDraftTests: XCTestCase {
    @MainActor
    func testOwnerSwitchAndPersistence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let drafts = Drafts(directory: dir, key: key)
        drafts.bind("alice")
        let privateText = "Сообщение, которое я пока не отправил"
        drafts.save(privateText, for: "chat")
        drafts.save("alice-post", for: Drafts.post)
        drafts.bind("bob")
        XCTAssertEqual(drafts.text(for: "chat"), "")
        XCTAssertEqual(drafts.text(for: Drafts.post), "")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first)
        let data = try Data(contentsOf: file)
        XCTAssertNil(data.range(of: Data(privateText.utf8)))
        drafts.save("bob-post", for: Drafts.post)
        drafts.bind("alice")
        XCTAssertEqual(drafts.text(for: "chat"), privateText)
        drafts.clear("chat")
        let reload = Drafts(directory: dir, key: key)
        reload.bind("alice")
        XCTAssertEqual(reload.text(for: "chat"), "")
        XCTAssertEqual(reload.text(for: Drafts.post), "alice-post")
        reload.removeAll()
        reload.bind("bob")
        XCTAssertEqual(reload.text(for: Drafts.post), "bob-post")
        let unavailable = Drafts(directory: dir, key: SymmetricKey(size: .bits256))
        unavailable.bind("bob")
        XCTAssertEqual(unavailable.text(for: Drafts.post), "")
    }

    @MainActor
    func testMigrationRequiresSuccessfulWrite() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        defaults.set("text", forKey: "draft.chat")
        defaults.set("other", forKey: "draft.unknown")
        defaults.set("post", forKey: "feed.draft")
        let key = SymmetricKey(size: .bits256)
        let drafts = Drafts(directory: dir, key: key)
        drafts.bind("alice")
        drafts.migrate(chats: ["chat"], defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "draft.chat"), "text")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        drafts.migrate(chats: ["chat"], defaults: defaults)
        XCTAssertNil(defaults.string(forKey: "draft.chat"))
        XCTAssertNil(defaults.string(forKey: "feed.draft"))
        XCTAssertEqual(defaults.string(forKey: "draft.unknown"), "other")
        let reload = Drafts(directory: dir, key: key)
        reload.bind("alice")
        XCTAssertEqual(reload.text(for: "chat"), "text")
        XCTAssertEqual(reload.text(for: Drafts.post), "post")
    }
}
