import Foundation
import Observation
import SwiftUI
#if canImport(NexusCore)
import NexusCore
#endif

/// Volatile and account-scoped. Never put message identifiers into preferences.
final class NXReadingMemory {
    private var anchors: [String: String] = [:]
    func clear() { anchors.removeAll() }
    subscript(chat: String) -> String? {
        get { anchors[chat] }
        set {
            if anchors.count >= 200, let first = anchors.keys.first { anchors[first] = nil }
            anchors[chat] = newValue
        }
    }
}

@Observable final class NXReader {
    @ObservationIgnored private var visible: [String:Int64] = [:]
    @ObservationIgnored private var lastAnchor: String?
    @ObservationIgnored private var lastSeq: Int64 = 0
    @ObservationIgnored private var atEnd = false
    private(set) var started = false
    private(set) var away = false
    private(set) var count = 0
    private(set) var jumpTicket: UUID?

    // A scroll request is not a read receipt. Keep the button and unread
    // counter until the viewport confirms arrival, including during a fling.
    func requestBottom() { jumpTicket = UUID() }
    func cancelJump() {
        guard jumpTicket != nil else { return }
        jumpTicket = nil
        tail(atEnd)
    }

    @MainActor func settleBottom(_ ticket: UUID?, scroll: () -> Void) async {
        guard let ticket, jumpTicket == ticket, !Task.isCancelled else { return }
        var stable = false
        for delay: UInt64 in [0, 32, 52, 80, 120, 160, 200, 240, 260] {
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: delay * 1_000_000) } catch { return }
            }
            guard !Task.isCancelled, jumpTicket == ticket else { return }
            if atEnd {
                if stable { break }
                stable = true
            } else {
                stable = false
                scroll()
            }
        }
        if jumpTicket == ticket { cancelJump() }
    }

    func entered(_ row: ChatMessage) {
        guard row.seq > 0, row.seq < Int64.max else { return }
        visible[row.id] = row.seq
        if let top = visible.min(by: { $0.value < $1.value }) { lastAnchor = top.key }
    }
    func left(_ id: String) {
        visible[id] = nil
        if let top = visible.min(by: { $0.value < $1.value }) { lastAnchor = top.key }
    }
    func save(_ memory: NXReadingMemory, chat: String) {
        if started { memory[chat] = away ? lastAnchor : nil }
    }
    func tail(_ shown: Bool) {
        atEnd = shown
        if started && jumpTicket == nil {
            away = !shown
            if shown { count = 0 }
        }
    }
    func follow() { away = false; count = 0 }
    func start(_ messages: [ChatMessage], owner: String?, unread: Int, anchor: String?, focused: Bool) -> String? {
        started = true
        lastSeq = messages.last(where: { $0.seq > 0 && $0.seq < Int64.max })?.seq ?? 0
        if focused { away = !atEnd; return nil }
        let incoming = messages.filter { $0.senderId != owner && !$0.isDeleted && $0.seq > 0 && $0.seq < Int64.max }
        let first = incoming.suffix(max(0,unread)).first?.id
        let saved = anchor.flatMap { id in messages.first(where: { $0.id == id && !$0.isDeleted })?.id }
        if let id = saved ?? first {
            away = !atEnd
            count = away ? min(unread,incoming.count) : 0
            return id
        }
        follow()
        return nil
    }
    func appended(_ rows: [ChatMessage], owner: String?) -> Bool {
        guard started else { return false }
        let unseen = rows.suffix(whileNewerThan: lastSeq)
        if let seq = unseen.last?.seq { lastSeq = seq }
        if away {
            count += unseen.filter { $0.senderId != owner && !$0.isDeleted }.count
            return false
        }
        return true
    }
}

private extension Array where Element == ChatMessage {
    func suffix(whileNewerThan seq: Int64) -> [ChatMessage] {
        var result: [ChatMessage] = []
        for row in reversed() {
            if row.seq == Int64.max || row.seq <= 0 { continue }
            if row.seq <= seq { break }
            result.append(row)
        }
        return Array(result.reversed())
    }
}

struct NXJumpButton: View {
    let count: Int
    let tint: Color
    let surface: Color
    let jump: () -> Void
    @Environment(\.nx) private var p
    var body: some View {
        Button(action: jump) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 17,weight: .bold)).foregroundStyle(tint)
                    .frame(width: 44,height: 44).background(surface, in: Circle())
                    .shadow(color: Color.black.opacity(0.15),radius: 6,y: 2)
                if count > 0 {
                    Text(count > 99 ? "99+" : String(count)).font(.system(size: 12,weight: .bold))
                        .foregroundStyle(p.accentText).padding(.horizontal,6).frame(minHeight: 20)
                        .background(p.accentSolid,in: Capsule()).offset(x: 3,y: -7)
                }
            }
        }.buttonStyle(.plain).padding(14).accessibilityLabel(Text("В конец переписки, новых: " + String(count)))
    }
}
