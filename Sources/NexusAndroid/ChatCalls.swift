import Foundation
import SwiftUI
#if canImport(NexusCore)
import NexusCore
#endif

/// Presentation only. Never insert call records into MLS history, receipts or the outbox.
struct NXChatCall: Identifiable, Equatable {
    let id: String
    let date: Date
    let outgoing: Bool
    let kind: APICallKind
    let status: String
    let duration: Int?

    init?(_ call: APICall, chatID: String, owner: String) {
        guard !owner.isEmpty, !call.initiatorId.isEmpty, call.chatId == chatID,
              ["ended", "missed", "declined", "busy", "failed"].contains(call.status),
              let date = DateParsing.date(from: call.startedAt) ?? DateParsing.date(from: call.endedAt)
        else { return nil }
        self.id = "call:" + call.id
        self.date = date
        outgoing = call.initiatorId == owner
        kind = call.kind
        status = call.status
        if let answer = DateParsing.date(from: call.answeredAt),
           let end = DateParsing.date(from: call.endedAt), end >= answer {
            duration = Int(end.timeIntervalSince(answer))
        } else {
            duration = nil
        }
    }

    var title: String {
        let noun = kind == .video ? "видеозвонок" : "звонок"
        if !outgoing && (status == "missed" || (status == "ended" && duration == nil)) {
            return "Пропущенный " + noun
        }
        return (outgoing ? "Исходящий " : "Входящий ") + noun
    }

    var detail: String {
        if let seconds = duration {
            if seconds < 60 {
                return String(seconds) + " " + RussianPlural.of(seconds, "секунда", "секунды", "секунд")
            }
            if seconds < 3600 { return String(format: "%d:%02d", seconds / 60, seconds % 60) }
            return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        switch status {
        case "declined": return "Отклонён"
        case "busy": return "Занято"
        case "failed": return "Сбой связи"
        default: return "Без ответа"
        }
    }
}

struct NXChatCallHistory {
    var entries: [NXChatCall] = []
    var cursor: String?
    var scope = ""

    func loading(api: APIClient, chatID: String, owner: String, older: Bool) async throws -> Self {
        let key = owner + "/" + chatID
        let before = older && scope == key ? cursor : nil
        let page = try await api.callHistory(before: before, limit: 100)
        try Task.checkCancellation()
        var result = scope == key ? self : Self()
        result.scope = key
        var known = Set(result.entries.map { $0.id })
        for call in page.calls {
            if let row = NXChatCall(call, chatID: chatID, owner: owner), known.insert(row.id).inserted {
                result.entries.append(row)
            }
        }
        result.entries.sort { $0.date < $1.date }
        let last = page.calls.last?.id
        if before != nil || scope != key {
            result.cursor = page.hasMore && last != before ? last : nil
        }
        return result
    }
}

enum NXChatLine: Identifiable {
    case message(ChatMessage)
    case call(NXChatCall)

    var id: String {
        switch self {
        case .message(let value): return value.id
        case .call(let value): return value.id
        }
    }

    var date: Date {
        switch self {
        case .message(let value): return value.createdAt
        case .call(let value): return value.date
        }
    }

    var messageValue: ChatMessage? {
        if case .message(let message) = self { return message }
        return nil
    }

    /// Keep server message sequence intact even if two devices disagree on time.
    static func merge(_ messages: [ChatMessage], calls: [NXChatCall]) -> [Self] {
        var result: [Self] = []
        var index = 0
        for message in messages {
            while index < calls.count && calls[index].date <= message.createdAt {
                result.append(.call(calls[index]))
                index += 1
            }
            result.append(.message(message))
        }
        for call in calls.dropFirst(index) { result.append(.call(call)) }
        return result
    }
}

struct NXChatCallCard: View {
    let call: NXChatCall
    let previous: Date?
    let fill: Color
    let ink: Color
    let redial: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            if previous.map({ !Calendar.current.isDate($0, inSameDayAs: call.date) }) ?? true {
                Text(NXDate.dayHeader(call.date))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ink)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(fill, in: Capsule())
                    .padding(.vertical, 6)
            }
            Button(action: redial) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(call.title).font(.system(size: 16, weight: .semibold))
                        HStack(spacing: 5) {
                            Text(call.outgoing ? "↗" : "↙")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(call.duration == nil ? Color.red : Color.green)
                            Text(NXDate.timeString(call.date) + " · " + call.detail)
                                .font(.system(size: 13, weight: .medium))
                        }
                    }
                    Image(systemName: call.kind == .video ? "video" : "phone")
                        .font(.system(size: 21, weight: .medium))
                }
                .foregroundStyle(ink)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(fill, in: RoundedRectangle(cornerRadius: 18))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(call.title + ", " + NXDate.timeString(call.date) + ", " + call.detail + ". Перезвонить"))
            .frame(maxWidth: .infinity, alignment: call.outgoing ? .trailing : .leading)
        }
        .padding(.vertical, 4)
    }
}
