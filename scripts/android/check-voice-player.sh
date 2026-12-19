#!/usr/bin/env bash
# Run the Android Swift playback state against a deterministic local bridge.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/main.swift" <<'SWIFT'
import Foundation
struct NXMedia { let mediaId: String }
enum AndroidBridge {
    static var playing = false
    static var position = 0.0
    static var speed = 1.0
    static func voiceIsPlaying() -> Bool { playing }
    static func voiceDuration() -> Double { 20 }
    static func voicePosition() -> Double { position }
    static func seekVoice(_ time: Double) { position = time }
    static func startVoicePlayback(_ path: String) -> Bool {
        guard path != "/missing" else { return false }
        playing = true; position = 0; speed = 1
        return true
    }
    static func pauseVoice(_ paused: Bool) -> Bool { playing = !paused; return true }
    static func setVoiceRate(_ rate: Double) -> Bool { precondition(playing); speed = rate; return true }
    static func stopVoicePlayback() { playing = false }
}
SWIFT
sed -n '/^final class AndroidVoicePlayer/,$p' Sources/NexusAndroid/AndroidVoice.swift |
    sed '/#if os(Android)/d; /#endif/d' >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
@MainActor func verify() async throws {
    let player = AndroidVoicePlayer()
    let url = URL(fileURLWithPath:"/audio")
    let previous = player.beginRequest()
    let current = player.beginRequest()
    precondition(!player.play(media:NXMedia(mediaId:"late"),url:url,request:previous))
    precondition(player.play(media:NXMedia(mediaId:"current"),url:url,request:current))
    precondition(!player.isPlaying("late") && player.isPlaying("current"))
    player.seek(fraction:0.35)
    precondition(player.togglePause() && !AndroidBridge.playing && player.progress == 0.35)
    player.cycleRate()
    precondition(!AndroidBridge.playing && player.rate == 1.5)
    player.seek(fraction:0.6)
    precondition(player.togglePause() && AndroidBridge.playing)
    precondition(AndroidBridge.position == 12 && AndroidBridge.speed == 1.5)
    player.cycleRate()
    precondition(AndroidBridge.speed == 2)
    player.cycleRate()
    precondition(AndroidBridge.speed == 1)
    let next = player.beginRequest()
    precondition(player.play(media:NXMedia(mediaId:"other"),url:url,request:next))
    AndroidBridge.position = 5
    try await Task.sleep(nanoseconds:250_000_000)
    precondition(player.isPlaying("other") && player.progress == 0.25)
    AndroidBridge.playing = false
    try await Task.sleep(nanoseconds:250_000_000)
    precondition(player.playingId == nil && player.progress == 0)
    precondition(!player.play(media:NXMedia(mediaId:"other"),url:url,request:next))
    print("PASS: stale downloads, pause, seek, resume, speed cycle, switching and completion")
}
try await verify()
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
