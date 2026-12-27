//
//  AndroidHistoryCache.swift
//  NexusAndroid
//
//  Локальный кэш РАСШИФРОВАННОЙ истории Android.
//
//  Зачем он нужен именно на Android: MLS application-ключи одноразовые, поэтому
//  после перезапуска процесса уже полученные сообщения повторно не
//  расшифровываются. Без кэша экран чата после перезапуска выглядел бы пустым,
//  хотя сервер отдаёт историю, — это и есть потеря переписки, а не «медленная
//  загрузка». iOS для этого использует ChatCache (Core/Cache.swift); Android
//  читает тот же общий слой, но своего кэша не имел.
//
//  Безопасность:
//   * на диске только шифротекст (ChaCha20-Poly1305), ключ выводится HKDF из
//     seed аккаунта — того же секрета, из которого выводится ключ MLS-хранилища
//     (DerivedSecretStore). Сам seed не сохраняется: он появляется только после
//     ввода ключа восстановления, значит и кэш читается только после входа;
//   * AAD — userId: запись, сделанная другим аккаунтом на этом устройстве, не
//     расшифруется и не будет показана (а при следующем сохранении
//     перезапишется своим);
//   * в файле нет MLS-ключей, конвертов и служебных байтов NXEK. Медиа-
//     дескрипторы содержат ключ медиафайла, но лежат только внутри
//     зашифрованного файла — без него скачать и открыть вложение нельзя.
//
//  Ёмкость: до 100 чатов по 300 последних сообщений. Это кэш для мгновенного
//  показа последней переписки, а не архив.
//

import Foundation
import NexusCore

struct AndroidHistoryCache {
    /// То, что удалось прочитать с диска: расшифрованная история и уже
    /// обработанные конверты. Повторный decrypt последних невозможен (ключ
    /// одноразовый), а попытка выглядела бы как ложный барьер read receipt.
    struct Snapshot {
        var messages: [String: [ChatMessage]] = [:]
        var handled: [String: Set<String>] = [:]
        var isEmpty: Bool { messages.isEmpty && handled.isEmpty }
    }

    private struct Payload: Codable {
        var userId: String
        var messages: [String: [ChatMessage]]
        /// Необязательно: старый файл кэша без этого поля остаётся читаемым
        /// (история покажется, а обработанные конверты будут переобработаны).
        var handled: [String: Set<String>]?
    }

    private let url: URL
    private let key: Data
    private let userId: String
    private let primitives: CryptoPrimitives

    /// nil — кэш недоступен (нет каталога/seed): история живёт только в памяти.
    /// Это не ошибка входа: без кэша чат работает, просто после перезапуска
    /// показывает только то, что сервер отдаст заново.
    init?(seed: Data, deviceId: String, userId: String,
          primitives: CryptoPrimitives = RustPrimitives()) {
        guard seed.count == 32, !userId.isEmpty else { return nil }
        guard let root = try? NexusPaths.appDirectory(),
              !deviceId.isEmpty else { return nil }
        let salt = Data(("nexus-android-history-v1|" + deviceId).utf8)
        let info = Data("nexus.android.history.v1".utf8)
        guard let derived = primitives.hkdfSHA256(ikm: seed,
                                                  salt: salt,
                                                  info: info,
                                                  count: 32) else { return nil }
        self.url = root.appendingPathComponent("history-cache.bin")
        self.key = derived
        self.userId = userId
        self.primitives = primitives
    }

    private func styleFile(_ chatID: String) -> URL {
        let name = Data((userId + "|" + chatID).utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
        return url.deletingLastPathComponent().appendingPathComponent("wall-" + name + ".bin")
    }

    func readStyle(_ chatID: String) -> AndroidChatStyle {
        let aad = Data(("nexus.chat-style.v1|" + userId + "|" + chatID).utf8)
        guard let file = try? Data(contentsOf: styleFile(chatID)), file.count > Self.nonceBytes,
              let data = primitives.chachaOpen(key: key, nonce: Data(file.prefix(Self.nonceBytes)),
                                               aad: aad, sealed: Data(file.dropFirst(Self.nonceBytes))),
              let result = try? JSONDecoder().decode(AndroidChatStyle.self, from: data) else { return AndroidChatStyle() }
        return result
    }

    func saveStyle(_ style: AndroidChatStyle, chatID: String) throws {
        let destination = styleFile(chatID)
        if style.photo == nil && style.colors == nil && style.outgoingHex == nil && style.incomingHex == nil {
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            return
        }
        let aad = Data(("nexus.chat-style.v1|" + userId + "|" + chatID).utf8)
        let data = try JSONEncoder().encode(style)
        guard let nonce = Self.randomNonce(),
              let bytes = primitives.chachaSeal(key: key, nonce: nonce, aad: aad, plaintext: data) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var file = nonce
        file.append(bytes)
        try file.write(to: destination, options: [.atomic])
    }

    // A small, separate file avoids rewriting hundreds of messages on each edit.
    private var draftsURL: URL {
        url.deletingLastPathComponent().appendingPathComponent("composer-" + userId + ".bin")
    }

    private var draftContext: Data { Data(("nexus.drafts.v1|" + userId).utf8) }

    func readDrafts() -> [String: String] {
        guard let file = try? Data(contentsOf: draftsURL), file.count > Self.nonceBytes,
              let data = primitives.chachaOpen(key: key, nonce: Data(file.prefix(Self.nonceBytes)),
                                               aad: draftContext, sealed: Data(file.dropFirst(Self.nonceBytes))),
              let result = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return result
    }

    @discardableResult func saveDrafts(_ drafts: [String: String]) -> Bool {
        if drafts.isEmpty {
            if FileManager.default.fileExists(atPath: draftsURL.path) {
                do { try FileManager.default.removeItem(at: draftsURL) } catch { return false }
            }
            return true
        }
        guard let nonce = Self.randomNonce(), let data = try? JSONEncoder().encode(drafts),
              let body = primitives.chachaSeal(key: key, nonce: nonce, aad: draftContext, plaintext: data) else { return false }
        var file = nonce
        file.append(body)
        do { try file.write(to: draftsURL, options: [.atomic]); return true }
        catch { return false }
    }

    private static let maxChats = 100
    private static let maxMessagesPerChat = 300
    private static let maxHandledPerChat = 2000
    private static let nonceBytes = 12

    /// Возвращает только кэш текущего аккаунта. Повреждённый/чужой файл —
    /// пустая история, а не падение: кэш никогда не важнее сети.
    func load() -> Snapshot {
        guard let sealed = try? Data(contentsOf: url),
              sealed.count > Self.nonceBytes + 16,
              let aad = userId.data(using: .utf8) else { return Snapshot() }
        let nonce = sealed.prefix(Self.nonceBytes)
        let body = sealed.dropFirst(Self.nonceBytes)
        guard let plain = primitives.chachaOpen(key: key,
                                               nonce: Data(nonce),
                                               aad: aad,
                                               sealed: Data(body)),
              let payload = try? JSONDecoder().decode(Payload.self, from: plain),
              payload.userId == userId else {
            return Snapshot()
        }
        return Snapshot(messages: payload.messages, handled: payload.handled ?? [:])
    }

    /// Атомарно сохраняет историю. Ошибка записи не пробрасывается: кэш —
    /// ускорение, а не источник истины; переписка остаётся в памяти и на сервере.
    func save(_ messages: [String: [ChatMessage]], handled: [String: Set<String>]) {
        guard let aad = userId.data(using: .utf8),
              let nonce = Self.randomNonce(),
              let plain = try? JSONEncoder().encode(Payload(userId: userId,
                                                            messages: Self.trim(messages),
                                                            handled: Self.trim(handled))),
              let sealed = primitives.chachaSeal(key: key,
                                                 nonce: nonce,
                                                 aad: aad,
                                                 plaintext: plain) else { return }
        var file = nonce
        file.append(sealed)
        try? file.write(to: url, options: [.atomic])
    }

    /// Удаляет кэш (например, при явной очистке данных). Обычный выход из
    /// аккаунта файл не трогает: тот же аккаунт после повторного входа снова
    /// увидит свою переписку.
    func remove() {
        try? FileManager.default.removeItem(at: draftsURL)
        try? FileManager.default.removeItem(at: url)
    }

    private static func trim(_ messages: [String: [ChatMessage]]) -> [String: [ChatMessage]] {
        var out: [String: [ChatMessage]] = [:]
        for (chatId, list) in messages.sorted(by: { $0.key < $1.key }).prefix(maxChats) {
            out[chatId] = Array(list.suffix(maxMessagesPerChat))
        }
        return out
    }

    private static func trim(_ handled: [String: Set<String>]) -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        for (chatId, ids) in handled.sorted(by: { $0.key < $1.key }).prefix(maxChats) {
            out[chatId] = Set(ids.sorted().suffix(maxHandledPerChat))
        }
        return out
    }

    private static func randomNonce() -> Data? {
        var generator = SystemRandomNumberGenerator()
        var bytes = Data(capacity: nonceBytes)
        for _ in 0..<nonceBytes {
            bytes.append(UInt8.random(in: 0...255, using: &generator))
        }
        return bytes
    }
}

struct AndroidChatStyle: Codable {
    var photo: Data?
    var zoom: Double = 1
    var dim: Double = 0.25
    // Existing installs can have a preset theme ID instead of individual colors.
    var colors: String?
    var outgoingHex: UInt32?
    var incomingHex: UInt32?
    var outgoingHexEnd: UInt32?
}
