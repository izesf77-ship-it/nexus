"""Exercise the actual Android send, retry and deletion code with a controlled transport."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2] / "Sources/NexusAndroid"
session = (root / "Session.swift").read_text()
actions = (root / "MessageActions.swift").read_text().replace("import NexusCore", "")

def method(start, end):
    a = session.index(start)
    return session[a:session.index(end, a)]

swift = actions + r"""
struct User { var id="local" }
struct APIChat { var id="chat"; var isSaved=false; var createdBy="local"; var myRole="owner"; var memberCount=1 }
enum Status { case sending, sent, failed }
struct Media { var localPath="path"; var cipherPath="cipher" }
struct ChatMessage {
    var id:String
    var chatId="chat"
    var seq:Int64=1
    var senderId="local"
    var text="hello"
    var createdAt=Date()
    var status=Status.sent
    var replyTo:String?
    var system:String?
    var media:Media?
    var forwardedFrom:String?
    var forwardedVerified:Bool?
    var isDeleted=false
}
struct AndroidMediaStore {
    static let shared = AndroidMediaStore()
    func removeOutbox(_ path: String) {}
}
enum Event { case messageSendStarted,mlsEncryptStarted,mlsEncryptSuccess,messageServerAccepted,messageSendFailed }
enum Field { case chatID,clientMessageID,kind,transport,byteCount,messageID,chatSeq,httpStatus,duplicate,errorClass }
enum NexusDiagnostics {
    static func record(_ event:Event, fields:[Field:String]) {}
    static func error(_ event:Event, result:String, fields:[Field:String]) {}
}
struct NXMessagePayload: Codable {
    let text:String
    let media:String?
    let forwardedFrom:String?
    let forwardedVerified:Bool?
}
struct CiphertextPayload { var ciphertextHex:String }
extension Data { var hexString:String { "mock" } }
enum ChatCryptoError: Error { case encryptFailed }
final class MLSChat {
    var ready:(()->Void)?
    func ensureGroup(for chat:APIChat) async throws { ready?() }
    func seal(_ data:Data,chatID:String) -> Data? { Data() }
    func encrypt(groupId:String, plaintext:Data) -> Data? { Data() }
}
struct Receipt { let messageId="server"; let chatSeq:Int64=4; var duplicate:Bool?=true }
@MainActor final class API {
    var ids=[String]()
    var deletes=[String]()
    var offline=true
    var hook:(() async -> Void)?
    func sendEnvelope(chatId:String, clientMsgId:String, type:String, payload:CiphertextPayload, replyTo:String?) async throws -> Receipt {
        precondition(chatId=="chat" && type=="mls_application" && replyTo=="original")
        ids.append(clientMsgId)
        await hook?()
        if offline { throw URLError(.timedOut) }
        return Receipt()
    }
    func deleteMessage(chatId:String, messageId:String) async throws {
        deletes.append(messageId)
        await hook?()
        if offline { throw URLError(.notConnectedToInternet) }
    }
}
@MainActor final class Session {
    enum Phase { case signedIn,signedOut }
    var phase = Phase.signedIn
    var me: User? = User()
    var openChat:APIChat?=APIChat()
    var chat:MLSChat?=MLSChat()
    var notesHistory:MLSChat?=MLSChat()
    var crypto:MLSChat?=MLSChat()
    var api=API()
    var messages=[ChatMessage]()
    var cached=[ChatMessage]()
    var editing,replyTarget,actionTarget:ChatMessage?
    var error:String?
    var composer="hello"
    var isSending=false
    var pendingComposerAction:UUID?
    var draftTexts=[String:String]()
    var mediaRetries=0
    func commitEdit(_ target:ChatMessage, action:UUID) async { fatalError() }
    func canonicalChatForAction(_ chat:APIChat) async -> APIChat? { chat }
    func flushDrafts() {}
    func refreshChatsSilently() async {}
    func retryMediaMessage(_ message:ChatMessage) async { mediaRetries += 1 }
    static func describe(_ error:Error)->String { "transport" }
    func upsertCached(_ msg:ChatMessage, chatId:String) { cached.append(msg) }
    func removeCached(messageId:String, chatId:String) { cached.removeAll{$0.id==messageId} }
    func restoredText()->String { "" }
""" + method('    @MainActor\n    public func send() async', '    // MARK: - Действия') + method(
    '    private var deletingMessages', '    /// Одна реакция') + method(
    '    @MainActor func applyDeletion(', '    private func removeCached(') + r"""
}
let s=Session()
s.replyTarget=ChatMessage(id:"original")
await s.send()
precondition(s.api.ids.count==1 && UUID(uuidString:s.api.ids[0]) != nil)
let failed=s.messages[0]
precondition(failed.status == .failed && failed.id==s.api.ids[0] && failed.replyTo=="original")
s.composer="next"
s.api.offline=false
s.api.hook={
    precondition(s.messages.first?.status == .sending)
    await s.retryMessage(failed)
    await s.delete(failed)
    s.messages.append(ChatMessage(id:"later",seq:5,senderId:"other"))
}
await s.retryMessage(failed)
await s.retryMessage(failed)
precondition(s.api.ids==[failed.id,failed.id] && s.api.deletes.isEmpty)
precondition(s.messages.map(\.id)==["server","later"] && s.messages.first?.status == .sent)
precondition(s.messages.first?.text=="hello" && s.composer=="next" && s.cached.count==1)
let sent=s.messages[0]
await s.delete(s.messages[1])
precondition(s.api.deletes.isEmpty)
s.api.offline=true
s.api.hook={
    await s.delete(sent)
    s.messages.append(ChatMessage(id:"incoming",seq:6,senderId:"other"))
}
await s.delete(sent)
precondition(s.messages.map(\.id)==["server","later","incoming"] && s.api.deletes==["server"])
s.api.hook=nil
s.api.offline=false
await s.delete(sent)
precondition(s.messages.map(\.id)==["later","incoming"] && s.cached.isEmpty)
s.messages=[failed]
s.replyTarget=failed
await s.delete(failed)
precondition(s.messages.isEmpty && s.replyTarget==nil && s.api.deletes.count==2)
var media=failed
media.media=Media()
s.messages=[media]
await s.retryMessage(media)
precondition(s.mediaRetries==1 && s.api.ids.count==2)
var race=[failed,ChatMessage(id:"server",seq:4)]
NXMessageActions.confirm(sent,replacing:failed.id,in:&race)
precondition(race.count==1 && race[0].id=="server")
for invalid in [ChatMessage(id:"x",chatId:"wrong",status:.failed),
                ChatMessage(id:"x",senderId:"other",status:.failed),
                ChatMessage(id:"x",status:.failed,system:"marker"),
                ChatMessage(id:"x",status:.failed,isDeleted:true)] {
    s.messages=[invalid]
    await s.retryMessage(invalid)
    await s.delete(invalid)
}
precondition(s.api.ids.count==2 && s.api.deletes.count==2)
s.messages=[failed]
s.chat?.ready={s.chat=MLSChat();s.messages=[]}
await s.retryMessage(failed)
precondition(s.api.ids.count==2 && s.messages.isEmpty)
s.openChat=APIChat(isSaved:true, memberCount:2)
s.messages=[failed]
await s.retryMessage(failed)
precondition(s.api.ids.count==2 && s.messages.first?.status == .failed)
print("PASS: failed text, stable ID and reply, double taps, concurrent delivery/deletion, local discard, stale session, owner checks and media retry routing")
"""
with tempfile.TemporaryDirectory() as work:
    file = Path(work) / "main.swift"
    file.write_text(swift)
    subprocess.run([os.environ.get("SWIFT_FRONTEND", "swift-frontend"), "-interpret", str(file)],
                   check=True, timeout=45, cwd=work)
