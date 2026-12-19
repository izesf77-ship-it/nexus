"""Compare iOS and Android recording decisions without opening a microphone."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
ios = (root / "ios/Nexus/Features/RecordingRules.swift").read_text()
android = (root / "Sources/NexusAndroid/AndroidVoice.swift").read_text()

def section(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]

source = "import Foundation\n"
source += section(ios, "enum NXRecordingVerdict", "enum VideoNoteRecordingRules")
source += section(android, "enum AndroidVoiceFormat", "struct AndroidVoiceTake")
# Only the microphone and the already-recorded take are stubs. The gesture,
# release, waveform and timer implementations come directly from the clients.
source += """
struct AndroidVoiceTake {}
final class AndroidGesture {
    var isRecording = true, isStarting = false, isHolding = true
    var isLocked = false, cancelArmed = false, holdTargetsPending = false
    var holdStartedWhileRecording = false
    var pendingTake: AndroidVoiceTake?
    var elapsed = 0.0
    var result = VoiceRecordingGestureOutcome.keepRecording
    func consumePendingTake() -> AndroidVoiceTake? { fatalError() }
    func cancel() { result = .cancel }
    func stop() async -> AndroidVoiceTake? { result = .send; return nil }
"""
source += section(android, "    func updateHold(", "    private func consumePendingTake(")
source += section(android, "    static func compact(", "\n}")
source += """
}
precondition(VoiceRecordingRules.minimumDuration == AndroidVoiceFormat.minimumTakeDuration)
precondition(VoiceRecordingRules.maximumDuration == AndroidVoiceFormat.maximumDuration)
precondition(VoiceRecordingRules.liveBars == AndroidVoiceFormat.liveBars)
var count = 0
for seconds in [0.0, 0.34, 0.35, 0.49, 0.5, 0.51, 59.9, 60.0, 299.8, 300.0] {
    precondition(VoiceRecordingRules.format(seconds) == AndroidVoiceFormat.clock(seconds))
    for x: Double in [-150, -90, -89, 0, 27] {
        for y: Double in [-99, -52, -51, 0, 10] {
            for next in [CGSize(width:x, height:y), .zero, CGSize(width:-110,height:0),
                         CGSize(width:0,height:-70)] {
                var left = VoiceRecordingGesture()
                left.begin()
                let right = AndroidGesture()
                right.elapsed = seconds
                for move in [CGSize(width:x, height:y), next] {
                    left.update(translation:move)
                    right.updateHold(translationX:move.width, translationY:move.height)
                    precondition(left.isLocked == right.isLocked && left.cancelArmed == right.cancelArmed)
                }
                _ = await right.endHold()
                precondition(left.release(elapsed:seconds) == right.result)
                count += 1
            }
        }
    }
}
for length in [0, 1, 2, 10, 47, 48, 49, 300, 2400] {
    let samples = (0..<length).map { CGFloat($0 % 101) / 100 }
    let bars = samples.map { max(10, Int($0 * 100)) }
    precondition(VoiceRecordingRules.compactWaveform(samples) == AndroidGesture.compact(bars))
}
print("PASS: matching outcomes for", count, "recording gestures, 10 timer values and 9 waveforms")
"""
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "main.swift"
    path.write_text(source)
    subprocess.run([os.environ.get("SWIFT_FRONTEND", "swift-frontend"), "-interpret", str(path)], check=True)
