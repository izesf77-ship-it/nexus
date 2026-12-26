"""Run ChatView's delayed presentation code against rapid navigation sequences."""
import os
from pathlib import Path
import subprocess
import tempfile

source = (Path(__file__).resolve().parents[2] / "Sources/NexusAndroid/ChatView.swift").read_text()
method = source[source.index("    private func afterDismissal"):source.index("    private func systemBack")]
swift = """
import Foundation
@MainActor enum NXChatBack { static var owner: UUID? }
struct Chat { let id: String }
@MainActor final class Harness {
    var pendingSheet: Task<Void, Never>?
    var session: Harness { self }
    var actionTarget: String?
    var openChat: Chat? = Chat(id: "A")
    let chatKey = "A"
    let backToken = UUID()
    var callScope = "owner/A"
    var leaving = false, callActive = false, showMenu = false, showPeer = false
    var showMembers = false, showBackground = false, showLibrary = false
    var showStickers = false, showAttach = false, showEmoji = false
    var showPhoto = false, showForward = false
    var presented: [String] = []
    func request(_ id: String) -> Task<Void, Never> {
        afterDismissal { self.presented.append(id) }
        return pendingSheet!
    }
""" + method + """
}
let screen = Harness()
NXChatBack.owner = screen.backToken
let first = screen.request("files")
let second = screen.request("wallpaper")
await first.value
await second.value
precondition(screen.presented == ["wallpaper"])
let leaving = screen.request("closed chat")
screen.openChat = nil
await leaving.value
screen.openChat = Chat(id: "A")
let reopened = screen.request("old instance")
NXChatBack.owner = UUID()
await reopened.value
NXChatBack.owner = screen.backToken
let account = screen.request("old account")
screen.callScope = "other/A"
await account.value
let menu = screen.request("second sheet")
screen.showMenu = true
await menu.value
screen.showMenu = false
let incoming = screen.request("incoming call")
screen.callActive = true
await incoming.value
precondition(screen.presented == ["wallpaper"])
print("PASS: latest sheet wins, exit, reopen, account change, conflicting menu, incoming call")
"""
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / 'main.swift'
    path.write_text(swift)
    subprocess.run([os.environ.get("SWIFT_FRONTEND", "swift-frontend"), "-interpret", str(path)], check=True, timeout=30)
