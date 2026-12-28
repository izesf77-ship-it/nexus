import XCTest
@testable import Nexus

final class LocalOutboxTests: XCTestCase {
    struct Row: Identifiable, Equatable {
        let id: String
        var state = "sending"
        var upload: String?
    }

    func testSwitchWhileOfflineAndRetryInPlace() throws {
        let outbox = NXLocalOutbox<Row>()
        let row = Row(id: "local")
        outbox.enqueue(row, in: "first")
        outbox.enqueue(row, in: "first")
        XCTAssertTrue(outbox.merged(with: [], in: "other").isEmpty)
        _ = outbox.update(row.id, in: "first") { $0.upload = "receipt" }
        _ = outbox.update(row.id, in: "first") { $0.state = "failed" }
        let history = [Row(id: "earlier", state: "sent")]
        let reopened = outbox.merged(with: history, in: "first")
        XCTAssertEqual(reopened, history + [Row(id: "local", state: "failed", upload: "receipt")])
        _ = outbox.update(row.id, in: "first") { $0.state = "sending" }
        XCTAssertEqual(outbox.remove(row.id, in: "first")?.upload, "receipt")
        XCTAssertNil(outbox.update(row.id, in: "first") { $0.state = "failed" })
        XCTAssertEqual(outbox.merged(with: history, in: "first"), history)
    }

    func testCancellationLeavingAndSigningOut() {
        let outbox = NXLocalOutbox<Row>()
        let first = Row(id: "one")
        let second = Row(id: "two")
        outbox.enqueue(first, in: "a")
        outbox.enqueue(second, in: "b")
        XCTAssertNil(outbox.remove(first.id, in: "b"))
        XCTAssertEqual(outbox.merged(with: [first], in: "a"), [first])
        XCTAssertEqual(outbox.discard(chat: "a"), [first])
        XCTAssertTrue(outbox.merged(with: [], in: "a").isEmpty)
        XCTAssertEqual(outbox.clear(), [second])
        XCTAssertNil(outbox.update(second.id, in: "b") { $0.upload = "late" })
        XCTAssertTrue(outbox.merged(with: [], in: "b").isEmpty)
    }
}
