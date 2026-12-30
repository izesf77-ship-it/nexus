import Foundation
import XCTest
@testable import Nexus

final class OrganizerTests: XCTestCase {
    @MainActor func testOwnerIsolationFailureAndRestart() async throws {
        let store = NXDaily()
        var copy = ""
        store.bind(owner:"alice",raw:"") { copy = $0; return true }
        let entry = NXEntry(kind:.task,text:"личное")
        XCTAssertTrue(store.add(entry))
        store.bind(owner:"bob",raw:"") { _ in false }
        XCTAssertTrue(store.value.entries.isEmpty)
        XCTAssertFalse(store.add(entry))
        XCTAssertTrue(store.value.entries.isEmpty)
        store.bind(owner:"alice",raw:copy) { _ in false }
        XCTAssertEqual(store.value.entries.first?.text,entry.text)
        XCTAssertFalse(store.remove(entry))
        store.bind(owner:"alice",raw:"broken") { _ in XCTFail("No overwrite"); return true }
        XCTAssertFalse(store.add(entry))
    }

    @MainActor func testClaimSurvivesInterruptedSend() async {
        let store = NXDaily()
        var persisted = ""
        store.bind(owner:"alice",raw:"") { persisted = $0; return true }
        let item = NXEntry(kind:.send,text:"позже",chat:"chat",date:.distantPast)
        XCTAssertTrue(store.add(item))
        let task = Task { @MainActor in
            await store.run(owner:"alice",canSend:{ _ in true }) { sent in
                XCTAssertEqual(sent.id,item.id)
                store.bind(owner:nil,raw:"",persist:nil)
            }
        }
        for _ in 0..<100 where store.owner != nil { await Task.yield() }
        task.cancel()
        await task.value
        store.bind(owner:"alice",raw:persisted,persist:nil)
        XCTAssertEqual(store.value.entries.first?.claimed,true)
    }

    func testReadWhileReceivingAndJumpPriority() {
        let rows = (1...6).map { ChatMessage(id:String($0),chatId:"room",seq:Int64($0),
             senderId:$0 == 4 ? "me" : "other",text:"body",createdAt:Date(),status:.sent) }
        let reader = NXReader()
        XCTAssertEqual(reader.start(Array(rows.prefix(5)),owner:"me",unread:2,anchor:nil,focused:false),"3")
        XCTAssertFalse(reader.appended(rows,owner:"me"))
        XCTAssertEqual(reader.count,3)
        XCTAssertFalse(reader.appended(rows,owner:"me"))
        XCTAssertEqual(reader.count,3)
        reader.tail(true)
        XCTAssertEqual(reader.count,0)
        XCTAssertTrue(reader.appended(rows,owner:"me"))
        XCTAssertNil(NXReader().start(rows,owner:"me",unread:3,anchor:"1",focused:true))
    }
}

extension OrganizerTests {
    func testDraftCollisionAndWorkspaceBoundary() throws {
        let id = "01J8Z9K3M4N5P6Q7R8S9T0V1W4"
        let delayed = NXEntry(kind:.send,text:"local only",chat:id,date:Date())
        var data = NXDailyData(entries:[delayed])
        let local = NXWorkspace.current(data,[id:"с телефона",NXDaily.key:"local only"])
        let remote = NXWorkspace.current(data,[id:"с компьютера"])
        let merged = try local.merging(remote,base:NXWorkspace())
        XCTAssertEqual(merged.drafts,[id:"с компьютера"])
        XCTAssertEqual(merged.notes.values.first?.text,"с телефона")
        XCTAssertFalse(String(decoding:try JSONEncoder().encode(merged),as:UTF8.self).contains("local only"))
        merged.apply(to:&data,revision:1)
        XCTAssertEqual(data.entries.last?.id,delayed.id)
        XCTAssertEqual(NXWorkspace.current(data,merged.drafts),merged)
        let removed = try NXWorkspace().merging(merged,base:merged)
        XCTAssertTrue(removed.notes.isEmpty && removed.drafts.isEmpty)
    }

    func testSelectiveCleanupNeverFollowsSymlinks() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:dir) }
        let a = dir.appendingPathComponent("a")
        let b = dir.appendingPathComponent("b")
        let link = dir.appendingPathComponent("link")
        try Data([1]).write(to:a)
        try Data([1,2]).write(to:b)
        try fm.createSymbolicLink(at:link,withDestinationURL:b)
        let files = [NXDownload(path:a,chat:"1",category:"photo"),
                     NXDownload(path:b,chat:"2",category:"audio"),
                     NXDownload(path:link,chat:"1",category:"photo")]
        XCTAssertEqual(NXDownload.scan(files+files).total,3)
        XCTAssertEqual(NXDownload.scan(files,purge:true,chat:"1").total,2)
        XCTAssertTrue(fm.fileExists(atPath:link.path))
        XCTAssertEqual(try Data(contentsOf:b),Data([1,2]))
    }
}

extension OrganizerTests {
    @MainActor func testJumpKeepsUnreadUntilStableAndRetriesLostFling() async {
        let row = ChatMessage(id:"1", chatId:"room", seq:1, senderId:"other", text:"Привет", createdAt:Date(), status:.sent)
        let reader = NXReader()
        _ = reader.start([row], owner:"me", unread:1, anchor:nil, focused:false)
        reader.requestBottom()
        var attempts = 0
        await reader.settleBottom(reader.jumpTicket) {
            attempts += 1
            XCTAssertTrue(reader.away)
            XCTAssertEqual(reader.count, 1)
            if attempts == 2 { reader.tail(true); reader.tail(false) }
            if attempts == 3 { reader.tail(true) }
        }
        XCTAssertEqual(attempts, 3)
        XCTAssertFalse(reader.away)
        XCTAssertEqual(reader.count, 0)
        XCTAssertNil(reader.jumpTicket)
        reader.tail(false)
        reader.requestBottom()
        let old = reader.jumpTicket
        reader.requestBottom()
        await reader.settleBottom(old) { XCTFail("Stale jump") }
        reader.cancelJump()
        XCTAssertTrue(reader.away)
    }

    @MainActor func testMissedJumpDoesNotHideButton() async {
        let reader = NXReader()
        _ = reader.start([], owner:"me", unread:0, anchor:nil, focused:true)
        reader.requestBottom()
        await reader.settleBottom(reader.jumpTicket) {}
        XCTAssertTrue(reader.away)
        XCTAssertNil(reader.jumpTicket)
    }

    func testDirectoryRequiresExplicitUsername() {
        for text in ["hello", "моя заметка", "@ab", "@name password", "name@example.org", "@user&q=", "@@someone"] {
            XCTAssertNil(NXLocalSearch.handle(text))
        }
        XCTAssertEqual(NXLocalSearch.handle(" @Alice_2 "), "alice_2")
        XCTAssertEqual(NXLocalSearch.handle("Alice", confirmed:true), "alice")
        XCTAssertNil(NXLocalSearch.handle("private phrase", confirmed:true))
    }
}
