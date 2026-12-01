//
//  Cache.swift
//  NEXUS
//
//  Локальный кэш: список чатов, расшифрованная история и черновики.
//  Нужен для двух вещей, без которых мессенджер ощущается медленным:
//  список открывается мгновенно, а в самолёте видно переписку.
//

import Foundation
import UIKit

@MainActor
final class ChatCache {
    static let shared = ChatCache()

    struct Store: Codable {
        var chats: [APIChat] = []
        var messages: [String: [ChatMessage]] = [:]
    }

    private let fileURL: URL
    private var store: Store

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nexus", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("cache.json")
        self.fileURL = url
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(Store.self, from: data) {
            self.store = decoded
        } else {
            self.store = Store()
        }
    }

    func cachedChats() -> [APIChat] {
        store.chats
    }

    func saveChats(_ chats: [APIChat]) {
        store.chats = chats
        persist()
    }

    func cachedMessages(for chatId: String) -> [ChatMessage] {
        store.messages[chatId] ?? []
    }

    func saveMessages(_ messages: [ChatMessage], for chatId: String) {
        // Держим последние 300 на чат: достаточно для офлайна, не растёт бесконечно.
        store.messages[chatId] = Array(messages.suffix(300))
        persist()
    }

    func clear() {
        store = Store()
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(store) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

enum Drafts {
    private static let prefix = "draft."

    static func text(for chatId: String) -> String {
        UserDefaults.standard.string(forKey: prefix + chatId) ?? ""
    }

    static func save(_ text: String, for chatId: String) {
        if text.isEmpty {
            UserDefaults.standard.removeObject(forKey: prefix + chatId)
        } else {
            UserDefaults.standard.set(text, forKey: prefix + chatId)
        }
    }

    static func clear(_ chatId: String) {
        UserDefaults.standard.removeObject(forKey: prefix + chatId)
    }
}

enum Haptics {
    static func tap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func error() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}
