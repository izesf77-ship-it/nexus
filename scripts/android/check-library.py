"""Run the actual Android library link parser and its grouping logic on offline data."""
import os
from pathlib import Path
import tempfile
import subprocess

source = (Path(__file__).resolve().parents[2] / "Sources/NexusAndroid/ChatLibrary.swift").read_text()
swift = """
import Foundation
enum NXMediaKind: String { case photo, video, videoNote, document, voice, audio, sticker }
struct NXMedia { let kind: NXMediaKind; let name: String }
struct ChatMessage {
    let id: String
    let text: String
    var isDeleted = false
    var chatId = "a"
    let createdAt = Date()
    var media: NXMedia?
}
"""
swift += source[source.index("struct NXLibraryLink:"):source.index("struct NXChatLibrary:")]
swift += """
struct Session { var messages: [ChatMessage] }
struct Chat { let id: String }
let chat = Chat(id: "a")
let query = ""
let session = Session(messages: [
    ChatMessage(id:"1", text:"https://site.test/a",media:NXMedia(kind:.videoNote,name:"1.mp4")),
    ChatMessage(id:"2", text:"https://site.test/b", isDeleted:true),
    ChatMessage(id:"3", text:"https://site.test/c", chatId:"b"),
    ChatMessage(id:"4", text:"file:///abc ftp://site.test http://login:pw@other.test/ https://"),
    ChatMessage(id:"5", text:"📷 https://site.test/a <http://site.test/d>", media:NXMedia(kind:.photo,name:"фото.jpg")),
    ChatMessage(id:"6", text:"HTTPS://site.test/e")
])
"""
swift += source[source.index("        let term ="):source.index("        return NXPanel")]
swift += """
precondition(links.map { $0.url.path } == ["/e","/d","/a"])
precondition(links.map { $0.messageID } == ["6","5","5"])
precondition(groups[.photo]?.first?.id == "5" && groups[.videoNote]?.first?.id == "1")
precondition(groups.count == 2)
print("PASS: media sections, chat and deletion boundaries, distinct HTTP(S) links, Unicode, newest jump target")
"""
with tempfile.TemporaryDirectory() as work:
    file = Path(work) / "main.swift"
    file.write_text(swift)
    subprocess.run([os.environ.get("SWIFT_FRONTEND", "swift-frontend"), "-interpret", str(file)],
                   check=True, timeout=30)
