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
        return iso.date(from: string) ?? isoPlain.date(from: string)
    }
}
