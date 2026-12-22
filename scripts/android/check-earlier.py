"""Run Android paging and merge methods against fake pages, cache and decoder."""
import subprocess, os, tempfile
from pathlib import Path

session = (Path(__file__).resolve().parents[2] / "Sources/NexusAndroid/Session.swift").read_text()
swift = r"""
import Foundation
struct APIChat { var id="a"; var type="direct"; var isSaved=false }
struct ChatMessage { let id:String; let seq:Int64; var chatId="a"; var isDeleted=false }
struct APIMessage {
    let id:String; let chatSeq:Int64; var chatId="a"; var type="mls_application"
    var deletedAt:String?; var editedAt:String?
}
struct Page { let messages:[APIMessage]; let hasMore:Bool }
final class API {
    var pages = [Page]()
    var cursors = [Int64]()
    var onRequest:(()->Void)?
    func messages(chatId:String, before:Int64, limit:Int) async throws -> Page {
        precondition(limit == 50)
        cursors.append(before)
        onRequest?()
        if pages.isEmpty { throw URLError(.notConnectedToInternet) }
        return pages.removeFirst()
    }
}
struct Report { var messages:[ChatMessage]; var handledItemIDs:Set<String> }
final class MLSChat {
    var attempted = [String]()
    func decodeWithReport(_ rows:[APIMessage], chat:APIChat) -> Report {
        attempted.append(contentsOf:rows.map(\.id))
        let decoded = rows.filter { $0.id != "unavailable" && $0.type != "mls_commit" }
        return Report(messages:decoded.map { ChatMessage(id:$0.id,seq:$0.chatSeq) },
                      handledItemIDs:Set(rows.map(\.id)))
    }
}
struct Cache {
    func save(_ history:[String:[ChatMessage]],handled:[String:Set<String>]) {}
}
final class TestSession {
    let api = API()
    enum Phase { case signedIn }
    var phase = Phase.signedIn
    var chat:MLSChat? = MLSChat()
    var openChat:APIChat? = APIChat()
    var decodedHistory = [String:[ChatMessage]]()
    var handledEnvelopeIDs = [String:Set<String>]()
    var messages = [ChatMessage]()
    var historyCache:Cache? = Cache()
    func start(_ n:Int64) { resetEarlier(n) }
"""
swift += session[session.index('    private(set) var earlierCursor:'):session.index('    @MainActor\n    public func open(_ chat: APIChat)')]
for name in ['private static func oldestSeq(', 'private func cacheDecoded(']:
    start = session.index(name)
    swift += session[start:session.index('\n    }',start)+6]+'\n'
swift += r"""
}
let s = TestSession()
let target = APIChat()
s.messages = [.init(id:"latest",seq:100)]
s.handledEnvelopeIDs["a"] = ["seen"]
s.decodedHistory["a"] = [.init(id:"cached",seq:90), .init(id:"deleted",seq:89)]
s.start(100)
s.api.pages = [
    Page(messages:[
        APIMessage(id:"wrong",chatSeq:1,chatId:"b"),
        APIMessage(id:"zero",chatSeq:0),
        APIMessage(id:"ignored",chatSeq:100),
        APIMessage(id:"new",chatSeq:97), APIMessage(id:"new",chatSeq:97),
        APIMessage(id:"cached",chatSeq:90),
        APIMessage(id:"deleted",chatSeq:89,deletedAt:"now"),
        APIMessage(id:"seen",chatSeq:88),
        APIMessage(id:"unavailable",chatSeq:87)
    ],hasMore:true),
    Page(messages:[APIMessage(id:"commit",chatSeq:82,type:"mls_commit")],hasMore:true),
    Page(messages:[APIMessage(id:"old",chatSeq:80)],hasMore:false)]
await s.loadEarlier(target,maxPages:8)
precondition(s.api.cursors == [100,87,82] && !s.loadingEarlier && s.earlierCursor == nil)
precondition(s.messages.map(\.id) == ["old","cached","new","latest"])
precondition(s.chat!.attempted == ["new","unavailable","commit","old"])
precondition(!s.decodedHistory["a"]!.contains(where: { $0.id == "deleted" }))
s.start(80)
s.api.pages = (1...9).map { Page(messages:[APIMessage(id:"p"+String($0),chatSeq:80-Int64($0))],hasMore:true) }
await s.loadEarlier(target,maxPages:12)
precondition(s.earlierCursor == 72 && s.api.pages.count == 1)
await s.loadEarlier(target)
await s.loadEarlier(target)
precondition(s.earlierFailure != nil && s.earlierCursor == 71 && !s.loadingEarlier)
s.api.pages = [Page(messages:[APIMessage(id:"duplicate",chatSeq:71)],hasMore:true)]
await s.loadEarlier(target)
precondition(s.earlierCursor == nil && s.earlierFailure == nil)
s.start(70)
s.api.pages = [Page(messages:[APIMessage(id:"late",chatSeq:69)],hasMore:false)]
s.api.onRequest = { s.start(120) }
await s.loadEarlier(target)
precondition(s.earlierCursor == 120 && !s.chat!.attempted.contains("late"))
let notes = TestSession()
notes.start(100)
notes.handledEnvelopeIDs["a"] = ["fromOtherDevice"]
notes.api.pages = [Page(messages:[APIMessage(id:"fromOtherDevice",chatSeq:1)],hasMore:false)]
await notes.loadEarlier(APIChat(isSaved:true))
precondition(notes.messages.map(\.id) == ["fromOtherDevice"])
print("PASS: history paging, eight-page limit, order, cache hits, duplicates, tombstones, skipped rows, retry, stale results and Saved Messages")
"""
with tempfile.TemporaryDirectory() as work:
    file = Path(work) / "main.swift"
    file.write_text(swift)
    subprocess.run([os.environ.get("SWIFT_FRONTEND", "swift-frontend"), "-interpret", str(file)],
                   check=True, timeout=45, cwd=work)
