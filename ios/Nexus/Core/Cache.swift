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
    let drafts: Drafts
    private var needsWrite = false

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nexus", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("cache.bin")
        self.fileURL = url
        let key = ChatCache.loadOrCreateKey()
        self.key = key
        self.drafts = Drafts(directory: dir, key: key)

        // Never offer unscoped legacy preferences to a later sign-in.
        let legacy = !UserDefaults.standard.bool(forKey: "drafts.ownerUpgrade")
        defer { UserDefaults.standard.set(true, forKey: "drafts.ownerUpgrade") }
        if let key, let data = try? Data(contentsOf: url),
           let sealed = try? AES.GCM.SealedBox(combined: data),
           let plain = try? AES.GCM.open(sealed, using: key),
           let decoded = try? JSONDecoder().decode(Store.self, from: plain) {
            self.store = decoded
            if legacy, KeychainStore.load("refresh") != nil, let owner = CachedProfile.load()?.id {
                drafts.bind(owner)
                drafts.migrate(chats: decoded.chats.map(\.id))
            }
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

    func saveMessages(_ messages: [ChatMessage], for chatId: String, handled: Set<String>? = nil) {
        // Держим последние 300 на чат: достаточно для офлайна, не растёт бесконечно.
        let current = Array(messages.suffix(300))
        let changed = store.messages[chatId] != current
        if changed { store.messages[chatId] = current }
        let receiptsChanged = handled.map { updateHandled($0) } ?? false
        guard changed || receiptsChanged || needsWrite else { return }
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
        if updateHandled(ids) || needsWrite { persist() }
    }

    private func updateHandled(_ ids: Set<String>) -> Bool {
        guard ids != Set(store.handled ?? []) else { return false }
        let bounded = ids.count > 20_000 ? Array(ids.sorted().suffix(10_000)) : Array(ids)
        store.handled = bounded
        return true
    }

    /// Удалённый чат не должен воскресать из кэша при следующем запуске.
    func removeMessages(for chatId: String) {
        drafts.clear(chatId)
        store.messages[chatId] = nil
        persist()
    }

    func clear() {
        drafts.removeAll()
        needsWrite = false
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
        needsWrite = true
        guard let plain = try? JSONEncoder().encode(store) else { return }
        guard let sealed = try? AES.GCM.seal(plain, using: key).combined else { return }
        do {
            try sealed.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            needsWrite = false
        } catch { NexusLog.error("Encrypted cache write deferred") }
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

/// Independent from the conversation archive so typing never rewrites history.
@MainActor
final class Drafts {
    static let post = "feed/post"
    private let directory: URL
    private let key: SymmetricKey?
    private var owner: String?
    private var contents: [String: String] = [:]
    private var pending: Task<Void, Never>?
    private var dirty = false

    init(directory: URL, key: SymmetricKey?) {
        self.directory = directory
        self.key = key
    }

    private func file(_ id: String) -> URL {
        let name = Data(id.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent("composer-" + name + ".bin")
    }

    private func context(_ id: String) -> Data { Data(("nexus.ios.drafts.v1|" + id).utf8) }

    func bind(_ id: String?) {
        guard owner != id else { return }
        flush()
        owner = id
        contents = [:]
        dirty = false
        guard let id, let key, let data = try? Data(contentsOf: file(id)),
              let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key, authenticating: context(id)),
              let values = try? JSONDecoder().decode([String: String].self, from: plain) else { return }
        contents = values
    }

    func snapshot() -> [String:String] { contents }
    func replaceWorkspace(_ raw:String,drafts:[String:String]) -> Bool {
        let old = contents
        contents = contents.filter { !NXWorkspace.allowed($0.key) }
        contents.merge(drafts) { _,new in new }
        contents[NXDaily.key] = raw
        dirty = true
        if flush() { return true }
        contents = old
        dirty = true
        return false
    }

    func text(for chat: String) -> String { contents[chat] ?? "" }

    func save(_ text: String, for chat: String) {
        guard owner != nil, text != self.text(for: chat) else { return }
        contents[chat] = text.isEmpty ? nil : text
        dirty = true
        pending?.cancel()
        pending = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            self?.flush()
        }
    }

    func clear(_ chat: String) {
        save("", for: chat)
        flush()
    }

    @discardableResult
    func flush() -> Bool {
        pending?.cancel()
        pending = nil
        guard dirty else { return true }
        guard let id = owner, let key else { return false }
        do {
            let url = file(id)
            let data = try JSONEncoder().encode(contents)
            guard let sealed = try AES.GCM.seal(data, using: key, authenticating: context(id)).combined else { return false }
            try sealed.write(to: url, options: [.atomic, .completeFileProtection])
            dirty = false
            return true
        } catch { return false }
    }

    func removeAll() {
        pending?.cancel()
        pending = nil
        contents = [:]
        dirty = false
        if let owner { try? FileManager.default.removeItem(at: file(owner)) }
    }

    // Only the pre-upgrade cached session can claim old preferences. Defer
    // removal until the encrypted replacement is durably written.
    func migrate(chats: [String], defaults: UserDefaults = .standard) {
        guard owner != nil, key != nil else { return }
        var migrated: [String] = []
        for id in chats + [Self.post] {
            let name = id == Self.post ? "feed.draft" : "draft." + id
            guard let value = defaults.string(forKey: name), !value.isEmpty else { continue }
            if contents[id] == nil { save(value, for: id) }
            migrated.append(name)
        }
        if flush() { migrated.forEach { defaults.removeObject(forKey: $0) } }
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
