"""Run the real history publish path with deliberately reordered server replies."""
from pathlib import Path
import tempfile, os, subprocess

client = Path(__file__).resolve().parents[2] / "Sources/NexusAndroid"
source = (client / "Session.swift").read_text()
state = source[source.index("    private var historyRequest:"):source.index("\n    }", source.index("    private func resetHistoryRequest")) + 6]
method = source[source.index("    private func publishHistory"):source.index("    /// Итог сборки")]
swift = (client / "LocalOutbox.swift").read_text() + """
import Foundation
struct APIChat { let id: String; let type = "system"; let unreadCount = 1; let isSaved = false }
enum Status { case sent, sending, failed }
struct Message: Identifiable {
    let id: String
    let seq: Int64
    var chatId = "A"
    var status = Status.sent
    var isPending: Bool { status == .sending }
}
typealias ChatMessage = Message
struct Page {
    let messages: [Message]
    let earlier: Int64? = nil
    let unresolvedMinSeq: Int64? = nil
    let handledMaxSeq: Int64 = 0
}
final class Core {}
@MainActor final class Harness {
    var chat: Core? = Core()
    var openChat: APIChat?
    let localOutbox = NXLocalOutbox<Message>()
    var messages: [Message] = []
    var reads = [Int64]()
    var api: Harness { self }
    var unresolvedMinBarrier = [String:Int64]()
    var handledMaxSeqByChat = [String:Int64]()
    var pending = [CheckedContinuation<Page, Error>]()
    func messages(chatId: String, limit: Int) async throws -> Page {
        try await withCheckedThrowingContinuation { pending.append($0) }
    }
    func resetEarlier(_ cursor: Int64?) {}
    func loadHistory(for chat: APIChat, core: Core) async throws -> Page { fatalError() }
    func isDraftChat(_ id: String) -> Bool { false }
    static func systemMessage(chatId: String) -> (Message) -> Message? { { $0 } }
    func markRead(_ chat: APIChat, displayedMaxSeq: Int64?, unresolvedMinSeq: Int64?, handledMaxSeq: Int64) async {
        reads.append(handledMaxSeq)
    }
""" + state + "\n" + method + """
    func verifyMerge() {
        messages = [Message(id: "retry", seq: 4, status: .failed),
                    Message(id: "upload", seq: 5, status: .sending),
                    Message(id: "other", seq: 6, chatId: "B", status: .failed)]
        for row in messages { localOutbox.enqueue(row, in: row.chatId) }
        messages.removeAll()
        publishHistory([Message(id: "sent", seq: 1)], chatID: "A")
        precondition(messages.map { $0.id } == ["sent", "retry", "upload"])
        publishHistory([Message(id: "upload", seq: 5)], chatID: "A")
        precondition(messages.map { $0.id } == ["upload", "retry"])
    }
    func begin(_ id: String) async -> Task<Void, Never> {
        resetHistoryRequest()
        let item = APIChat(id: id)
        openChat = item
        let count = pending.count
        let job = Task { await self.loadMessages(for: item) }
        while pending.count == count { await Task.yield() }
        return job
    }
}
let h = Harness()
let first = await h.begin("A")
let second = await h.begin("B")
h.pending.removeFirst().resume(returning: Page(messages:[Message(id:"stale",seq:1)]))
await first.value
precondition(h.messages.isEmpty && h.isLoadingMessages && h.reads.isEmpty)
let third = await h.begin("A")
h.pending.removeFirst().resume(throwing: URLError(.timedOut))
await second.value
precondition(!h.historyFailed && h.isLoadingMessages)
let fourth = await h.begin("A")
h.pending.removeFirst().resume(returning: Page(messages:[Message(id:"older",seq:2)]))
await third.value
precondition(h.messages.isEmpty && h.isLoadingMessages)
h.pending.removeFirst().resume(throwing: URLError(.notConnectedToInternet))
await fourth.value
precondition(h.historyFailed && !h.isLoadingMessages)
let retry = await h.begin("A")
h.pending.removeFirst().resume(returning: Page(messages:[Message(id:"latest",seq:3)]))
await retry.value
precondition(!h.historyFailed && !h.isLoadingMessages && h.reads == [3] && h.messages.first?.id == "latest")
h.verifyMerge()
print("PASS: pending and failed sends, delayed reply, stale error, same chat reopened, retry, read isolation")
"""
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / 'main.swift'
    path.write_text(swift)
    subprocess.run([os.environ.get("SWIFT_FRONTEND", "swift-frontend"), "-interpret", str(path)], check=True, timeout=30)
