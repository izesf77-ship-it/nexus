#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
{
cat <<'SWIFT'
import Foundation
struct APIUser: Decodable, Equatable {}
struct APICallLiveKit: Decodable, Equatable {}
struct ChatMessage { let id: String; let createdAt: Date }
struct APIClient {
    func callHistory(before: String?, limit: Int) async throws -> APICallHistoryPage {
        let json = #"{"calls":[{"call_id":"qa1","chat_id":"chat","initiator_id":"local","kind":"audio","status":"ended","started_at":"2026-12-20T09:10:00Z","answered_at":"2026-12-20T09:10:04Z","ended_at":"2026-12-20T09:10:40Z"},{"call_id":"qa2","chat_id":"chat","initiator_id":"person","kind":"video","status":"missed","started_at":"2026-12-20T09:00:00Z","ended_at":"2026-12-20T09:00:30Z"}],"has_more":false}"#
        return try JSONDecoder().decode(APICallHistoryPage.self, from: Data(json.utf8))
    }
}
SWIFT
sed -n '/^enum NXInbox {/,/^}/p; /^enum RussianPlural {/,/^}/p; /^enum DateParsing {/,/^}/p' ios/Nexus/Core/Models.swift
sed -n '/^enum APICallKind:/,/^}/p; /^struct APICall:/,/^}/p; /^struct APICallHistoryPage:/,/^}/p' ios/Nexus/Core/API.swift
sed -n '/^struct NXChatCall:/,/^struct NXChatCallCard:/p' Sources/NexusAndroid/ChatCalls.swift | sed '$d'
cat <<'SWIFT'
let ids = ["new", "saved", "pin2", "old", "pin1"]
let rows = NXInbox.ordered(ids, pinned: { $0.hasPrefix("pin") }, saved: { $0 == "saved" })
precondition(rows == ["pin2", "pin1", "saved", "new", "old"])
let initial = try await NXChatCallHistory().loading(api: APIClient(), chatID: "chat", owner: "local", older: false)
let history = try await initial.loading(api: APIClient(), chatID: "chat", owner: "local", older: false)
precondition(history.entries.count == 2 && history.cursor == nil)
let missed = history.entries[0], connected = history.entries[1]
precondition(missed.title == "Пропущенный видеозвонок" && missed.duration == nil)
precondition(connected.title == "Исходящий звонок" && connected.detail == "36 секунд")
let lines = NXChatLine.merge([ChatMessage(id:"m1", createdAt: missed.date.addingTimeInterval(30))], calls: history.entries)
precondition(lines.map { $0.id } == ["call:qa2", "m1", "call:qa1"])
let other = try await history.loading(api: APIClient(), chatID: "other", owner: "local", older: false)
precondition(other.entries.isEmpty)
print("Inbox order and call history passed")
SWIFT
} >"$work/main.swift"
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
