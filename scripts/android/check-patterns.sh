#!/usr/bin/env bash
# Compare drawing operations from both mobile clients without a graphics runtime.
set -euo pipefail
cd "$(dirname "$0")/../.."
if grep -q '^import Foundation' Sources/NexusAndroid/ChatPattern.swift; then
    echo "Use only SwiftUI geometry types for Android wallpaper paths" >&2
    exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/patterns.swift" <<'SWIFT'
import Foundation
enum Command: Equatable {
    case move(CGPoint), line(CGPoint), quad(CGPoint, CGPoint), ellipse(CGRect)
}
struct Path {
    var commands: [Command] = []
    mutating func move(to point: CGPoint) { commands.append(.move(point)) }
    mutating func addLine(to point: CGPoint) { commands.append(.line(point)) }
    mutating func addQuadCurve(to end: CGPoint, control: CGPoint) { commands.append(.quad(end, control)) }
    mutating func addEllipse(in rect: CGRect) { commands.append(.ellipse(rect)) }
}
SWIFT
sed -n '/^enum NXPattern:/,/^}/p' ios/Nexus/Core/ThemeSupport.swift >> "$work/patterns.swift"
cat >> "$work/patterns.swift" <<'SWIFT'
struct Sample {
    let pattern: NXPattern
    var preset: Self { self }
SWIFT
sed -n '/^    private func patternPath(/,/^    }/p' Sources/NexusAndroid/ChatPattern.swift >> "$work/patterns.swift"
cat >> "$work/patterns.swift" <<'SWIFT'
    func reference(_ canvas: CGSize) -> [Command] {
        var commands: [Command] = []
SWIFT
# Flatten the separate iOS stroke calls to match Android's batched Path.
sed -n '/^struct NXPatternView:/,/^}/p' ios/Nexus/Design/ChatBackdrop.swift |
    sed -n '/^            switch pattern {/,/^            }$/p' |
    sed -E 's/context.stroke\(path, with:.*/commands.append(contentsOf: path.commands)/;s/context.fill\(Path\(ellipseIn: rect\).*/commands.append(.ellipse(rect))/' >> "$work/patterns.swift"
cat >> "$work/patterns.swift" <<'SWIFT'
        return commands
    }
    func verify(_ size: CGSize) {
        precondition(patternPath(size).commands == reference(size), "\(pattern) at \(size)")
    }
    func verifyEmpty() {
        precondition(patternPath(.zero).commands.isEmpty)
        precondition(patternPath(CGSize(width: CGFloat.infinity, height: 900)).commands.isEmpty)
    }
}
for pattern in [NXPattern.none, .contours, .grid, .lines, .waves, .dots] {
    let sample = Sample(pattern: pattern)
    sample.verifyEmpty()
    for (width, height) in [(320,568), (390,844), (412,915), (768,1024), (1024,1366)] {
        sample.verify(CGSize(width: width, height: height))
        sample.verify(CGSize(width: height, height: width))
    }
}
print("PASS: 60 iOS/Android wallpaper path comparisons and 12 invalid sizes")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/patterns.swift"
