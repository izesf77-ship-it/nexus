#!/usr/bin/env bash
# The iOS encoder and decoder used by the app are the interoperability oracle.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat ios/Nexus/Core/ThemeSupport.swift ios/Nexus/Design/ThemeModel.swift > "$work/main.swift"
sed '/^import NexusCore/d' Sources/NexusAndroid/ThemeLink.swift >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
struct IOSThemeLinks {
    static let maxPackageBytes = NXThemePackage.maxPackageBytes
    func decodePackage(_ data: Data) throws -> NXTheme { try NXThemePackage.decodePackage(data) }
SWIFT
sed -n '/^    func theme(fromLink/,/^    }/p; /^    func shareLink(for theme:/,/^    }/p' ios/Nexus/Design/Theme.swift >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
}
let ios = IOSThemeLinks()
var custom = NXTheme.nexus
custom.name = "Вечер / 🪁 + ="
custom.author = "Саша"
var count = 0
for original in NXThemeCatalog.builtIn + [custom] {
    let exported = try NXAndroidThemeLink.encode(original)
    precondition(ios.theme(fromLink: URL(string: exported)!) == original)
    let link = ios.shareLink(for: original)!
    var imported = NXAndroidThemeLink.decode(link)!
    precondition(imported.id != original.id && !NXThemeCatalog.isBuiltIn(imported.id))
    try imported.validate()
    imported.id = original.id
    precondition(imported == original)
    count += 1
}
var invalid = custom
invalid.bubble.radius = 90
precondition(NXAndroidThemeLink.decode(ios.shareLink(for: invalid)!) == nil)
precondition((try? NXAndroidThemeLink.encode(invalid)) == nil)
let good = ios.shareLink(for: custom)!
let data = good.lastPathComponent
for bad in ["https://theme/"+data, "nexus://u/"+data, "nexus://theme/x/"+data,
            "nexus://theme/","nexus://theme/123","nexus://theme/"+String(repeating:"A",count:90000),
            good.absoluteString+"?q",good.absoluteString+"#test",good.absoluteString+"/"] {
    precondition(NXAndroidThemeLink.decode(URL(string:bad)!) == nil)
}
print("PASS: iOS and Android exchanged \(count) themes in both directions, isolated incoming IDs and rejected invalid or oversized links")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
