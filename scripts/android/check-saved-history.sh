#!/usr/bin/env bash
# Requires the Swift frontend and cargo build -p nexus-crypto --lib.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat ios/Nexus/Core/CryptoPrimitives.swift >"$work/main.swift"
sed '/^import NexusCore$/d' Sources/NexusAndroid/RustPrimitives.swift >>"$work/main.swift"
cat >>"$work/main.swift" <<'SWIFT'
let seed = Data(repeating: 42, count: 32)
func device(_ owner: String, _ key: Data) -> SavedHistory {
    SavedHistory(seed: key, owner: owner, primitives: RustPrimitives())!
}
let a = device("alice", seed)
let b = device("alice", seed)
let note = Data("Список покупок 📎".utf8)
let first = a.seal(note, chatID: "notes")!
let other = b.seal(note, chatID: "notes")!
precondition(first != other && first.range(of: note) == nil)
precondition(a.open(other, chatID: "notes", sender: "alice") == note)
precondition(b.open(first, chatID: "notes", sender: "alice") == note)
precondition(b.open(first, chatID: "another", sender: "alice") == nil)
precondition(b.open(first, chatID: "notes", sender: "bob") == nil)
precondition(device("bob", seed).open(first, chatID: "notes", sender: "bob") == nil)
precondition(device("alice", Data(repeating: 3, count: 32)).open(first, chatID: "notes", sender: "alice") == nil)
for index in first.indices {
    var bad = first
    bad[index] ^= 1
    precondition(b.open(bad, chatID: "notes", sender: "alice") == nil)
    precondition(b.open(Data(first.prefix(index)), chatID: "notes", sender: "alice") == nil)
}
print("PASS: independent contexts, randomized sealing, account/chat/sender binding, wrong key, truncation and tamper rejection")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret -I Sources/NexusCryptoBridge -L target/debug -lnexus_crypto "$work/main.swift"
