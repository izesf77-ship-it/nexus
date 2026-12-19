#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/main.swift" <<'SWIFT'
import Foundation
struct APIUser {
    let id: String
    let displayName: String
    let username: String
    var official: Bool? = nil
}
enum NXSystemIdentity { static let userID = "system" }
SWIFT
sed -n '/^enum NXGroupPicker {/,/^}/p' Sources/NexusAndroid/NewChatView.swift >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
let anna = APIUser(id:"a",displayName:"Анна",username:"anna1")
let boris = APIUser(id:"b",displayName:"Борис",username:"borya")
let lena = APIUser(id:"l",displayName:"Елена",username:"helena")
func ids(_ query: String) -> [String] {
    NXGroupPicker.candidates(contacts:[boris, anna, anna], results:[
        anna, lena, APIUser(id:"o",displayName:"me",username:"owner"),
        APIUser(id:"system",displayName:"system",username:"system"),
        APIUser(id:"official",displayName:"official",username:"official",official:true)
    ], owner:"o", query:query).map(\.id)
}
precondition(ids("") == ["a","b","l"])
precondition(ids("АНН") == ["a"] && ids("YА").isEmpty && ids("Y") == ["b"])
precondition(NXGroupPicker.canCreate("Я", invitees:0, busy:false))
precondition(NXGroupPicker.canCreate(String(repeating:"А", count:64), invitees:31, busy:false))
precondition(!NXGroupPicker.canCreate(String(repeating:"А", count:65), invitees:1, busy:false))
precondition(!NXGroupPicker.canCreate("   ", invitees:1, busy:false))
precondition(!NXGroupPicker.canCreate("Group", invitees:1, busy:true))
precondition(!NXGroupPicker.canCreate("Group", invitees:32, busy:false))
print("PASS: group picker merges contacts, ignores duplicates and service users, enforces roster and title bounds")
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
