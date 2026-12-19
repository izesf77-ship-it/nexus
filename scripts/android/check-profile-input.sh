#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed -n '/^enum NXProfileRules {/,/^}/p' Sources/NexusAndroid/SettingsView.swift > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
for valid in ["abcd", "example", String(repeating: "z", count: 32)] {
    precondition(NXProfileRules.valid(valid))
}
for invalid in ["", "abc", "abcd1", "abc_d", "user name", "name.", "юзер", "аbcd", String(repeating: "a", count: 33)] {
    precondition(!NXProfileRules.valid(invalid))
}
print("PASS: profile rename boundaries, punctuation, mixed alphabets and digits")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
