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
