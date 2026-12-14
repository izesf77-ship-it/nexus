//
//  Cache.swift
//  NEXUS
//
//  Локальный кэш: список чатов, расшифрованная история и черновики.
//  Нужен для двух вещей, без которых мессенджер ощущается медленным:
//  список открывается мгновенно, а в самолёте видно переписку.
//
//  Кэш содержит открытый текст, поэтому на диск он попадает только
//  зашифрованным (AES-GCM, ключ в Keychain). Если ключ недоступен — кэш
//  живёт в памяти и на диск не пишется вовсе: молчаливая запись plaintext
//  обнулила бы смысл E2EE.
//

import Foundation
import UIKit
import CryptoKit

@MainActor
final class ChatCache {
    static let shared = ChatCache()

    struct Store: Codable {
        var chats: [APIChat] = []
        var messages: [String: [ChatMessage]] = [:]
        /// Обработанные MLS-элементы (message_id), которые нельзя повторно
        /// гонять через одноразовые ключи MLS после перезапуска: расшифрованные
        /// сообщения, NXEK, commit'ы, надгробия. Старый кэш без этого поля
        /// читается как пустой набор.
        var handled: [String]? = nil
    }

    private let fileURL: URL
    private let key: SymmetricKey?
    private var store: Store

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nexus", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("cache.bin")
        self.fileURL = url
        self.key = ChatCache.loadOrCreateKey()

        if let key, let data = try? Data(contentsOf: url),
           let sealed = try? AES.GCM.SealedBox(combined: data),
           let plain = try? AES.GCM.open(sealed, using: key),
           let decoded = try? JSONDecoder().decode(Store.self, from: plain) {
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

    func allMessages() -> [ChatMessage] {
        store.messages.values.flatMap { $0 }
    }

    func saveMessages(_ messages: [ChatMessage], for chatId: String) {
        // Держим последние 300 на чат: достаточно для офлайна, не растёт бесконечно.
        store.messages[chatId] = Array(messages.suffix(300))
        persist()
    }

    /// Идентификаторы уже обработанных MLS-элементов. Нужны, чтобы после
    /// перезапуска не расшифровывать повторно то, для чего одноразовый ключ
    /// MLS уже израсходован: иначе NXEK/старое сообщение выглядели бы как
    /// неразобранные и навсегда блокировали read receipt.
    func cachedHandledIDs() -> Set<String> {
        Set(store.handled ?? [])
    }

    func saveHandledIDs(_ ids: Set<String>) {
        let bounded = ids.count > 20_000 ? Array(ids.sorted().suffix(10_000)) : Array(ids)
        store.handled = bounded
        persist()
    }

    /// Удалённый чат не должен воскресать из кэша при следующем запуске.
    func removeMessages(for chatId: String) {
        store.messages[chatId] = nil
        persist()
    }

    func clear() {
        store = Store()
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Размер зашифрованного кэша на диске — для экрана «Данные и хранилище».
    func diskBytes() -> Int64 {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private func persist() {
        guard let key else { return }
        guard let plain = try? JSONEncoder().encode(store) else { return }
        guard let sealed = try? AES.GCM.seal(plain, using: key).combined else { return }
        try? sealed.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func loadOrCreateKey() -> SymmetricKey? {
        if let data = KeychainStore.load("cacheKey"), data.count == 32 {
            return SymmetricKey(data: data)
        }
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        do {
            try KeychainStore.saveVerified(raw, for: "cacheKey")
            return key
        } catch {
            NexusLog.error("cache key not persisted: \(error.localizedDescription)")
            return nil
        }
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
    private static var enabled: Bool { NXSettings.haptics }

    static func tap() {
        guard enabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    static func success() {
        guard enabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func error() {
        guard enabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}
