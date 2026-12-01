//
//  Models.swift
//  NEXUS
//
//  UI-модели. Отделены от сетевых (APIChat / APIMessage), чтобы экран
//  не зависел от формы JSON и мог показывать кэш, черновики и статусы.
//

import Foundation

enum MessageStatus: String, Codable {
    case sending
    case sent
    case failed
}

struct ChatMessage: Identifiable, Codable, Equatable {
    var id: String
    var chatId: String
    var seq: Int64
    var senderId: String
    var text: String
    var createdAt: Date
    var status: MessageStatus

    var isPending: Bool { status == .sending }
}

struct ChatItem: Identifiable, Equatable {
    var id: String
    var title: String
    var preview: String
    var date: Date?
    var unread: Int
    var peerId: String?
    var peerUsername: String?
}

/// Result of `nexus_add_member`: the commit goes to existing members, the
/// welcome only to the device being added. They are different MLS messages
/// with different audiences and must never be treated as interchangeable.
struct MemberAddition {
    let commit: Data
    let welcome: Data
}

extension APIChat {
    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        if let peer { return peer.displayName.isEmpty ? "@\(peer.username)" : peer.displayName }
        return "Диалог"
    }
}

enum DateParsing {
    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func date(from string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        if let parsed = iso.date(from: string) ?? isoPlain.date(from: string) {
            return parsed
        }
        // Go сериализует time.Time как RFC3339Nano: шесть знаков после точки,
        // а ISO8601DateFormatter ждёт миллисекунды. Обрезаем дробь и пробуем
        // снова — иначе время сообщения молча превращается в «сейчас».
        guard let normalized = trimmedFraction(string) else { return nil }
        return iso.date(from: normalized) ?? isoPlain.date(from: normalized)
    }

    private static func trimmedFraction(_ string: String) -> String? {
        guard let dot = string.firstIndex(of: ".") else { return nil }
        var end = string.index(after: dot)
        while end < string.endIndex, string[end].isNumber {
            end = string.index(after: end)
        }
        let fraction = string[string.index(after: dot)..<end]
        guard fraction.count > 3 else { return nil }
        let keepEnd = string.index(dot, offsetBy: 4)
        return String(string[..<keepEnd]) + String(string[end...])
    }
}
