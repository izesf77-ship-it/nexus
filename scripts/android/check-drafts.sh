#!/usr/bin/env bash
# Host check for the real Android cache codec. No Android account, network or user files.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export NEXUS_DRAFT_TEST_DIR="$work"
cat ios/Nexus/Core/CryptoPrimitives.swift > "$work/main.swift"
sed '/^import NexusCore$/d' Sources/NexusAndroid/RustPrimitives.swift >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
// Isolate the file system and the unrelated message payload.
struct ChatMessage: Codable { let id: String }
enum NexusPaths {
    static func appDirectory() throws -> URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["NEXUS_DRAFT_TEST_DIR"]!, isDirectory: true)
    }
}
SWIFT
sed '/^import NexusCore$/d' Sources/NexusAndroid/AndroidHistoryCache.swift >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
func cache(_ account: String, _ device: String = "android", _ seed: UInt8 = 31) -> AndroidHistoryCache {
    AndroidHistoryCache(seed: Data(repeating: seed, count: 32), deviceId: device, userId: account)!
}
let first = cache("alice")
let drafts = ["abc":"Купить цветы 💐", "draft-xyz":"Ещё не отправлено", "feed/post":"Моя публикация"]
precondition(first.saveDrafts(drafts))
let dir = try NexusPaths.appDirectory()
let file = dir.appendingPathComponent("composer-alice.bin")
let raw = try Data(contentsOf: file)
precondition(raw.range(of: Data(drafts["abc"]!.utf8)) == nil)
precondition(raw.range(of: Data(drafts["feed/post"]!.utf8)) == nil)
precondition(cache("alice").readDrafts() == drafts)
precondition(first.saveDrafts(drafts))
let again = try Data(contentsOf: file)
precondition(raw != again)
precondition(cache("alice", "other").readDrafts().isEmpty)
precondition(cache("alice", "android", 13).readDrafts().isEmpty)
try raw.write(to: dir.appendingPathComponent("composer-bob.bin"))
precondition(cache("bob").readDrafts().isEmpty)
cache("bob").saveDrafts(["abc":"Другая запись"])
first.save(["abc":[ChatMessage(id:"message")]], handled:["abc":["message"]])
precondition(cache("alice").readDrafts() == drafts)
var broken = raw
broken[broken.count - 1] ^= 1
try broken.write(to: file)
precondition(first.readDrafts().isEmpty)
first.saveDrafts(["abc":"Правка"])
precondition(first.readDrafts() == ["abc":"Правка"])
precondition(first.saveDrafts([:]))
precondition(!FileManager.default.fileExists(atPath: file.path))
precondition(first.load().messages["abc"]?.first?.id == "message")
precondition(cache("bob").readDrafts()["abc"] == "Другая запись")
let image = Data("private wallpaper".utf8)
let style = AndroidChatStyle(photo: image, zoom: 1.2, dim: 0.6, colors: "night")
try first.saveStyle(style, chatID: "abc")
let restored = cache("alice").readStyle("abc")
precondition(restored.photo == image && restored.zoom == 1.2 && restored.dim == 0.6 && restored.colors == "night")
precondition(first.readStyle("other").photo == nil)
precondition(cache("bob").readStyle("abc").photo == nil)
precondition(cache("alice", "other").readStyle("abc").photo == nil)
let old = try JSONDecoder().decode(AndroidChatStyle.self, from: Data(#"{"colors":"night","dim":0.3,"zoom":1}"#.utf8))
precondition(old.colors == "night" && old.incomingHex == nil && old.outgoingHex == nil)
let tint = AndroidChatStyle(outgoingHex: 0x4F46E5, incomingHex: 0xFFFFFF, outgoingHexEnd: 0x0B72CC)
try first.saveStyle(tint, chatID: "abc")
let custom = cache("alice").readStyle("abc")
precondition(custom.outgoingHex == tint.outgoingHex && custom.incomingHex == tint.incomingHex)
precondition(custom.outgoingHexEnd == tint.outgoingHexEnd && custom.photo == nil)
precondition(cache("bob").readStyle("abc").outgoingHex == nil)
try first.saveStyle(AndroidChatStyle(incomingHex: 0xFFFFFF), chatID: "abc")
precondition(first.readStyle("abc").incomingHex == 0xFFFFFF)
try first.saveStyle(AndroidChatStyle(), chatID: "abc")
precondition(first.readStyle("abc").photo == nil && first.readStyle("abc").incomingHex == nil)
print("PASS: existing themes, gradient without wallpaper, independent incoming override and reset")
print("PASS: private wallpapers, per-chat colors, zoom, dimming and reset")
print("PASS: drafts survive reload, remain separate from history and other accounts, reject tampering and clear after send")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret -I Sources/NexusCryptoBridge -L target/debug -lnexus_crypto "$work/main.swift"
