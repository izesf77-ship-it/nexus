//
//  AndroidStickerStore.swift
//  NexusAndroid
//
//  Система стикеров Android: встроенные emoji-паки + пользовательские наборы
//  из фото, избранное, недавние и сохранённые чужие наборы (UserSavedPacks).
//
//  Формат наборов и синхронизации общий с iOS — `Core/StickerPacks.swift`
//  (NXStickerPackRef / NXStickerPackManifest / NXStickerPackCrypto). Поэтому
//  набор, отправленный с iPhone, сохраняется на Android и наоборот. В чат
//  стикер по-прежнему уходит обычным изображением через MLS + медиа-E2EE;
//  метаданные набора — необязательное поле MLS-payload.
//
//  Каталог встроенных паков (id, названия, порядок эмодзи, цвета фона)
//  ОБЯЗАН совпадать с iOS: ios/Nexus/Features/StickerBuiltIn.swift. Меняя
//  его, меняйте оба места. Рисует встроенные плитки Kotlin
//  (`StickerBridge`/`StickerRenderer`), потому что нативный Swift не может
//  работать с android.graphics.Bitmap.
//
//  Приватные файлы и ключи наборов изолированы по аккаунтам, зашифрованы
//  на диске тем же механизмом, что используется для защищённых вложений.
//  У старого state.json не было владельца. Он не импортируется при входе.
//  Публичные наборы используют отдельный каталог NXPublicLibrary.
//

import Foundation
import Observation
import SwiftUI
import NexusCore

#if os(Android)
import SkipFuse
#endif

// MARK: - Модели

struct AndroidSticker: Identifiable, Codable, Equatable, Hashable {
    let id: String
    let addedAt: Date

    /// Встроенные плитки общедоступны. Приватные файлы всегда зашифрованы.
    var isBuiltIn: Bool { AndroidStickerCatalog.isBuiltIn(id) }
    var fileName: String { id + (isBuiltIn ? ".png" : ".bin") }
}

/// Набор стикеров. `cover` — первый стикер набора (вычисляется, в JSON не
/// хранится). Встроенные наборы строятся из каталога, пользовательские
/// кодируются в state.json целиком.
struct AndroidStickerPack: Identifiable, Codable, Equatable {
    /// `var`: локальный legacy-набор «Мои стикеры» получает стабильный
    /// серверный id при первой публикации (см. publishPack).
    var id: String
    var title: String
    let builtIn: Bool
    var stickers: [AndroidSticker]
    var createdAt: Date
    var author: String? = nil
    var authorID: String? = nil
    var revision: Int? = nil
    var packKey: Data? = nil
    var shareToken: String? = nil
    /// true — набор сохранён из чужой коллекции (read-only в пикере).
    var saved: Bool? = nil
    var publishedDigest: Data? = nil
    var serverAvailable: Bool? = nil

    var cover: AndroidSticker? { stickers.first }
    var isSavedCollectionPack: Bool { saved == true }
    var isOwnedCustomPack: Bool { !builtIn && saved != true }
}

// MARK: - Встроенный каталог

struct AndroidStickerRecipe: Equatable {
    let stickerID: String
    let emoji: String
    let backgroundHex: String
}

struct AndroidStickerBuiltInPack: Equatable {
    let id: String
    let title: String
    let backgroundHex: String
    let emojis: [String]

    var recipes: [AndroidStickerRecipe] {
        emojis.enumerated().map { index, emoji in
            AndroidStickerRecipe(stickerID: AndroidStickerCatalog.stickerID(packID: id, index: index),
                                 emoji: emoji,
                                 backgroundHex: backgroundHex)
        }
    }
}

enum AndroidStickerCatalog {
    static let builtInPrefix = "builtin-"
    static let stickerSide = 512
    static let builtInAddedAt = Date(timeIntervalSince1970: 0)

    /// Тот же каталог, что ios/Nexus/Features/StickerBuiltIn.swift.
    /// id стикера — "<packID>-NN".
    static let builtInPacks: [AndroidStickerBuiltInPack] = [
        AndroidStickerBuiltInPack(id: "builtin-emotions", title: "Эмоции", backgroundHex: "FFE7A8",
                                  emojis: ["😀", "😂", "😍", "😎", "🤔", "😴", "😭", "🤩"]),
        AndroidStickerBuiltInPack(id: "builtin-reactions", title: "Реакции", backgroundHex: "FFD7E2",
                                  emojis: ["👍", "❤️", "🔥", "🎉", "👏", "💯", "🙏", "✨"]),
        AndroidStickerBuiltInPack(id: "builtin-animals", title: "Животные", backgroundHex: "CFEFDA",
                                  emojis: ["🐱", "🐶", "🐼", "🦊", "🐸", "🐝", "🦄", "🐙"]),
        AndroidStickerBuiltInPack(id: "builtin-food", title: "Еда", backgroundHex: "FFDCC2",
                                  emojis: ["🍕", "🍔", "🍟", "🍩", "☕️", "🍓", "🍿", "🥑"]),
    ]

    static func isBuiltIn(_ stickerID: String) -> Bool {
        stickerID.hasPrefix(builtInPrefix)
    }

    static func stickerID(packID: String, index: Int) -> String {
        "\(packID)-\(String(format: "%02d", index + 1))"
    }

    static func recipe(forStickerID id: String) -> AndroidStickerRecipe? {
        for pack in builtInPacks {
            if let recipe = pack.recipes.first(where: { $0.stickerID == id }) {
                return recipe
            }
        }
        return nil
    }

    static func builtInSticker(id: String) -> AndroidSticker? {
        guard let recipe = recipe(forStickerID: id) else { return nil }
        return AndroidSticker(id: recipe.stickerID, addedAt: builtInAddedAt)
    }
}

// MARK: - Мост к Kotlin

/// Тонкая обёртка над `nexus.android.StickerBridge` через AnyDynamicObject —
/// тот же приём, что у AndroidBridge/MediaBridge. Строки и числа, никаких
/// байтов: Kotlin рисует PNG прямо в файл по абсолютному пути.
enum AndroidStickerBridge {
    #if os(Android)
    private static let bridge: AnyDynamicObject? =
        try? AnyDynamicObject(forStaticsOfClassName: "nexus.android.StickerBridge")
    #endif

    static func renderTile(path: String, emoji: String, backgroundHex: String, side: Int) -> Bool {
        #if os(Android)
        guard let bridge else { return false }
        let ok: Bool? = try? bridge.renderEmojiTile(path, emoji, backgroundHex, side)
        return ok ?? false
        #else
        return false
        #endif
    }
}

// MARK: - Хранилище

/// Наблюдаемое хранилище стикеров (Observation, как Session/AndroidVoice).
/// Методы вызываются с главного потока UI. Тесты (если появятся в модуле)
/// могут создать экземпляр с временным каталогом: `init(root:)`.
@Observable
final class AndroidStickerStore {

    private(set) var customPacks: [AndroidStickerPack] = []
    /// Наборы, сохранённые из чужих сообщений/коллекций. Read-only: их
    /// состав обновляется с сервера, а не из локального фото-пикера.
    private(set) var savedPacks: [AndroidStickerPack] = []
    private(set) var favoriteIDs: [String] = []
    private(set) var recentIDs: [String] = []

    private(set) var recentPublic: [String] = []
    func usedPublic(_ id: String) {
        recentPublic.removeAll { $0 == id }
        recentPublic.insert(id, at: 0)
        recentPublic = Array(recentPublic.prefix(Self.maxRecents))
        persist()
    }

    static let maxRecents = 24
    static let defaultPackID = "custom-mine"
    static let defaultPackTitle = "Мои стикеры"

    /// Все наборы: сначала встроенные, затем собственные, затем сохранённые.
    var packs: [AndroidStickerPack] { builtInPacks + customPacks + savedPacks }

    var favoriteStickers: [AndroidSticker] { favoriteIDs.compactMap { sticker(withID: $0) } }
    var recentStickers: [AndroidSticker] { recentIDs.compactMap { sticker(withID: $0) } }

    private var builtInPacks: [AndroidStickerPack] {
        AndroidStickerCatalog.builtInPacks.map { pack in
            AndroidStickerPack(id: pack.id,
                               title: pack.title,
                               builtIn: true,
                               stickers: pack.recipes.map {
                                   AndroidSticker(id: $0.stickerID,
                                                  addedAt: AndroidStickerCatalog.builtInAddedAt)
                               },
                               createdAt: AndroidStickerCatalog.builtInAddedAt)
        }
    }

    /// id набора «Мои стикеры». Обычно legacy `custom-mine`; после первой
    /// публикации — его серверный UUID.
    private var minePackID: String
    private let stateFileName = "collection.bin"
    private let storageKey: Data?
    private let directory: URL
    private let fm = FileManager.default

    init(owner: String? = nil, seed: Data? = nil, root: URL? = nil) {
        self.minePackID = Self.defaultPackID
        // Never associate the old unscoped directory with a later login.
        let rootDir = root ?? (try? NexusPaths.appDirectory())
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let base = rootDir.appendingPathComponent("stickers-v4", isDirectory: true)
        if let owner, !owner.isEmpty, let seed, seed.count == 32,
           let digest = NXMediaCipher.sha256(data: Data(owner.utf8)) {
            let folder = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
            directory = base.appendingPathComponent(folder, isDirectory: true)
            storageKey = RustPrimitives().hkdfSHA256(ikm: seed, salt: digest,
                info: Data("nexus.android.sticker-files.v1".utf8), count: 32)
        } else {
            directory = base.appendingPathComponent("public", isDirectory: true)
            storageKey = nil
        }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
    }

    private func protect(_ bytes: Data, at url: URL) throws {
        guard let storageKey, let sealed = NXMediaCipher.sealData(bytes, key: storageKey,
                  aad: Data(url.lastPathComponent.utf8)) else { throw SyncError.unreadable }
        try sealed.write(to: url, options: .atomic)
    }

    private func readProtected(_ url: URL) -> Data? {
        guard let storageKey, let file = try? Data(contentsOf: url) else { return nil }
        return NXMediaCipher.openData(file, key: storageKey, aad: Data(url.lastPathComponent.utf8))
    }

    // MARK: Файлы

    /// URL файла стикера. Встроенный PNG генерируется лениво при первом
    /// обращении (Kotlin StickerBridge), пользовательский уже лежит на диске.
    func url(for sticker: AndroidSticker) -> URL {
        let file = directory.appendingPathComponent(sticker.fileName)
        if sticker.isBuiltIn, !fm.fileExists(atPath: file.path) {
            _ = writeBuiltInAsset(for: sticker)
        }
        return file
    }

    /// Байты стикера для отправки существующим `Session.sendSticker(data:)`.
    /// nil — файл не сгенерирован/не читается; в этом случае UI обязан
    /// сказать об ошибке, а не отправлять пустоту.
    func data(for sticker: AndroidSticker) -> Data? {
        let file = url(for: sticker)
        guard fm.fileExists(atPath: file.path) else { return nil }
        if sticker.isBuiltIn { return try? Data(contentsOf: file) }
        return readProtected(file)
    }

    @discardableResult
    private func writeBuiltInAsset(for sticker: AndroidSticker) -> Bool {
        guard let recipe = AndroidStickerCatalog.recipe(forStickerID: sticker.id) else { return false }
        let file = directory.appendingPathComponent(sticker.fileName)
        return AndroidStickerBridge.renderTile(path: file.path,
                                               emoji: recipe.emoji,
                                               backgroundHex: recipe.backgroundHex,
                                               side: AndroidStickerCatalog.stickerSide)
    }

    // MARK: Наборы

    func pack(withID id: String) -> AndroidStickerPack? {
        packs.first { $0.id == id }
    }

    /// Набор, которому принадлежит стикер: нужен при отправке, чтобы
    /// приложить к сообщению метаданные именно этого набора.
    func pack(containing sticker: AndroidSticker) -> AndroidStickerPack? {
        if let builtIn = AndroidStickerCatalog.builtInPacks.first(where: {
            $0.recipes.contains { $0.stickerID == sticker.id }
        }) {
            return AndroidStickerPack(id: builtIn.id,
                                      title: builtIn.title,
                                      builtIn: true,
                                      stickers: builtIn.recipes.map {
                                          AndroidSticker(id: $0.stickerID,
                                                         addedAt: AndroidStickerCatalog.builtInAddedAt)
                                      },
                                      createdAt: AndroidStickerCatalog.builtInAddedAt)
        }
        return (customPacks + savedPacks).first { pack in
            pack.stickers.contains { $0.id == sticker.id }
        }
    }

    func sticker(withID id: String) -> AndroidSticker? {
        if let builtIn = AndroidStickerCatalog.builtInSticker(id: id) { return builtIn }
        for pack in customPacks + savedPacks {
            if let sticker = pack.stickers.first(where: { $0.id == id }) { return sticker }
        }
        return nil
    }

    @discardableResult
    func createPack(title: String) -> AndroidStickerPack? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var id = UUID().uuidString.lowercased()
        while pack(withID: id) != nil {
            id = UUID().uuidString.lowercased()
        }
        let pack = AndroidStickerPack(id: id, title: trimmed, builtIn: false,
                                      stickers: [], createdAt: Date())
        customPacks.append(pack)
        persist()
        return pack
    }

    @discardableResult
    func renamePack(_ packID: String, title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = customPacks.firstIndex(where: { $0.id == packID }),
              customPacks[index].isOwnedCustomPack else { return false }
        customPacks[index].title = trimmed
        persist()
        return true
    }

    /// Удаляет набор из личной коллекции (свой или сохранённый), файлы его
    /// стикеров и ссылки на них в избранном/недавних. Встроенные наборы
    /// удалить нельзя; серверную копию удаляет вызывающий UI.
    @discardableResult
    func deletePack(_ packID: String) -> Bool {
        let removed: AndroidStickerPack
        if let index = customPacks.firstIndex(where: { $0.id == packID }) {
            removed = customPacks.remove(at: index)
        } else if let index = savedPacks.firstIndex(where: { $0.id == packID }) {
            removed = savedPacks.remove(at: index)
        } else {
            return false
        }
        // Удалили «Мои стикеры» — следующий фото-стикер без набора создаст
        // новый набор с новым id, а не переиспользует удалённый серверный.
        if removed.id == minePackID {
            let fresh = UUID().uuidString.lowercased()
            minePackID = fresh
        }
        let removedIDs = Set(removed.stickers.map(\.id))
        let stillUsed = Set((customPacks + savedPacks).flatMap { $0.stickers.map(\.id) })
        for sticker in removed.stickers where !stillUsed.contains(sticker.id) {
            try? fm.removeItem(at: url(for: sticker))
        }
        let goneIDs = removedIDs.subtracting(stillUsed)
        favoriteIDs.removeAll { goneIDs.contains($0) }
        recentIDs.removeAll { goneIDs.contains($0) }
        persist()
        return true
    }

    // MARK: Стикеры

    /// Добавляет фото-стикер в пользовательский набор (прозрачный PNG 512×512).
    /// `packID == nil` — в «Мои стикеры» (создаётся при необходимости).
    /// Встроенный набор фотографиями не наполняется — nil. Сохранённые чужие
    /// наборы read-only.
    @discardableResult
    func add(png: Data, to packID: String? = nil) -> AndroidSticker? {
        let targetID = packID ?? minePackID
        guard !AndroidStickerCatalog.isBuiltIn(targetID) else { return nil }
        let index: Int
        if let existing = customPacks.firstIndex(where: { $0.id == targetID }) {
            guard customPacks[existing].isOwnedCustomPack else { return nil }
            index = existing
        } else if targetID == minePackID {
            index = ensureDefaultPack()
        } else {
            return nil
        }
        guard NXStickerStill.valid(png, mime: "image/png"),
              customPacks[index].stickers.count < NXStickerPackLimits.maxStickers else { return nil }
        var used = png.count
        for item in customPacks[index].stickers {
            guard let existing = data(for: item) else { return nil }
            if existing == png { return item }
            used += existing.count
        }
        guard used <= NXStickerPackLimits.maxStickerTotalBytes else { return nil }
        let sticker = AndroidSticker(id: UUID().uuidString.lowercased(), addedAt: Date())
        do {
            try protect(png, at: directory.appendingPathComponent(sticker.fileName))
        } catch {
            return nil
        }
        customPacks[index].stickers.insert(sticker, at: 0)
        persist()
        return sticker
    }

    /// Удаляет пользовательский стикер из набора, файл и записи
    /// избранного/недавних. Встроенный стикер не удаляется.
    func remove(_ sticker: AndroidSticker) {
        guard !sticker.isBuiltIn else { return }
        var removed = false
        for index in customPacks.indices {
            guard customPacks[index].isOwnedCustomPack else { continue }
            let before = customPacks[index].stickers.count
            customPacks[index].stickers.removeAll { $0.id == sticker.id }
            if customPacks[index].stickers.count != before { removed = true }
        }
        try? fm.removeItem(at: url(for: sticker))
        favoriteIDs.removeAll { $0 == sticker.id }
        recentIDs.removeAll { $0 == sticker.id }
        if removed { persist() }
    }

    func remove(_ sticker: AndroidSticker, fromPack packID: String) {
        guard let index = customPacks.firstIndex(where: { $0.id == packID }),
              customPacks[index].isOwnedCustomPack,
              customPacks[index].stickers.contains(where: { $0.id == sticker.id }) else { return }
        remove(sticker)
    }

    // MARK: Избранное и недавние

    func isFavorite(_ sticker: AndroidSticker) -> Bool {
        favoriteIDs.contains(sticker.id)
    }

    func toggleFavorite(_ sticker: AndroidSticker) {
        guard self.sticker(withID: sticker.id) != nil else { return }
        if let index = favoriteIDs.firstIndex(of: sticker.id) {
            favoriteIDs.remove(at: index)
        } else {
            favoriteIDs.insert(sticker.id, at: 0)
        }
        persist()
    }

    func recordUse(_ sticker: AndroidSticker) {
        guard self.sticker(withID: sticker.id) != nil else { return }
        recentIDs.removeAll { $0 == sticker.id }
        recentIDs.insert(sticker.id, at: 0)
        if recentIDs.count > Self.maxRecents {
            recentIDs.removeLast(recentIDs.count - Self.maxRecents)
        }
        persist()
    }

    // MARK: - Синхронизация наборов (UserSavedPacks)

    /// Ошибки публикации/сохранения набора. Текст показывается в окне набора.
    enum SyncError: LocalizedError {
        case notOwner
        case unreadable
        case noAccountKey
        case unavailable
        case conflict
        case server(String)

        var errorDescription: String? {
            switch self {
            case .notOwner: return "Менять можно только свой набор"
            case .unreadable: return "Не удалось прочитать стикеры набора"
            case .noAccountKey: return "Войдите заново, чтобы синхронизировать набор с аккаунтом"
            case .unavailable: return "Набор больше недоступен на сервере"
            case .conflict: return "Набор изменился на другом устройстве. Обновите коллекцию и повторите"
            case .server(let message): return message
            }
        }
    }

    /// Собирает manifest из локального состава пользовательского набора.
    /// Встроенные и сохранённые чужие наборы не публикуются.
    func localManifest(for pack: AndroidStickerPack, revision: Int) -> NXStickerPackManifest? {
        guard !pack.builtIn, pack.saved != true else { return nil }
        guard let token = pack.shareToken, token.count >= NXStickerPackLimits.minTokenLength else { return nil }
        var items: [NXStickerPackItem] = []
        for sticker in pack.stickers where !sticker.isBuiltIn {
            guard let data = data(for: sticker), !data.isEmpty,
                  data.count <= NXStickerPackLimits.maxStickerBytes else { continue }
            let mime = data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
            items.append(NXStickerPackItem(id: sticker.id, mime: mime, data: data))
        }
        guard !items.isEmpty else { return nil }
        return NXStickerPackManifest(id: pack.id,
                                     title: pack.title,
                                     author: pack.author,
                                     authorID: pack.authorID,
                                     revision: max(1, revision),
                                     createdAt: pack.createdAt.timeIntervalSince1970,
                                     stickers: items,
                                     shareToken: token)
    }

    /// Отпечаток локального состава для сравнения с последней публикацией.
    func contentSignature(for pack: AndroidStickerPack) -> Data? {
        guard let manifest = localManifest(for: pack, revision: 1) else { return nil }
        return NXStickerPackCrypto.contentDigest(manifest)
    }

    /// Ссылка набора для MLS-сообщения (для встроенного — только состав).
    func packRef(for pack: AndroidStickerPack) -> NXStickerPackRef? {
        let ref: NXStickerPackRef
        if pack.builtIn {
            ref = NXStickerPackRef(id: pack.id, title: pack.title, author: "NEXUS",
                                   authorID: nil, revision: 1, builtIn: true,
                                   stickerIDs: pack.stickers.map(\.id), key: nil, token: nil)
        } else {
            let revision = max(pack.revision ?? 1, 1)
            ref = NXStickerPackRef(id: pack.id, title: pack.title, author: pack.author,
                                   authorID: pack.authorID, revision: revision, builtIn: false,
                                   stickerIDs: pack.stickers.map(\.id), key: pack.packKey,
                                   token: pack.shareToken)
        }
        guard let clean = ref.validated(),
              clean.encodedByteCount <= NXStickerPackLimits.maxRefBytes else { return nil }
        return clean
    }

    /// Публикует (или обновляет) пользовательский набор на сервере. Тот же
    /// алгоритм, что на iOS: неизменённый набор не перезаливается, при
    /// конфликте ревизии берётся актуальная с сервера.
    @discardableResult
    func publishPack(_ packID: String,
                     api: APIClient,
                     accountSeed: Data?,
                     userID: String,
                     author: String?,
                     crypto: CryptoPrimitives) async throws -> AndroidStickerPack {
        guard let index = customPacks.firstIndex(where: { $0.id == packID }) else {
            throw SyncError.notOwner
        }
        var pack = customPacks[index]
        guard !pack.builtIn else { throw SyncError.notOwner }
        if !NXStickerPackRef.isValidCustomPackID(pack.id) {
            let oldID = pack.id
            var fresh = UUID().uuidString.lowercased()
            while customPacks.contains(where: { $0.id == fresh })
                    || savedPacks.contains(where: { $0.id == fresh }) {
                fresh = UUID().uuidString.lowercased()
            }
            pack.id = fresh
            if oldID == minePackID || oldID == Self.defaultPackID {
                minePackID = fresh
                }
        }
        if pack.packKey == nil || pack.packKey?.count != NXStickerPackLimits.packKeyLength {
            pack.packKey = NXStickerPackCrypto.newPackKey()
        }
        if pack.shareToken == nil || pack.shareToken?.isEmpty == true {
            pack.shareToken = NXStickerPackCrypto.newToken()
        }
        if pack.author == nil || pack.author?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            let clean = author?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let clean, !clean.isEmpty { pack.author = clean }
        }
        if !userID.isEmpty { pack.authorID = userID }
        guard let key = pack.packKey, key.count == NXStickerPackLimits.packKeyLength,
              let token = pack.shareToken, token.count >= NXStickerPackLimits.minTokenLength else {
            throw SyncError.unreadable
        }
        customPacks[index] = pack
        persist()

        guard var manifest = localManifest(for: pack, revision: (pack.revision ?? 0) + 1),
              let signature = NXStickerPackCrypto.contentDigest(manifest) else {
            throw SyncError.unreadable
        }
        if let published = pack.publishedDigest, published == signature,
           let revision = pack.revision, revision >= 1 {
            return pack
        }
        guard let seed = accountSeed,
              let accountKey = NXStickerPackCrypto.deriveAccountKey(seed: seed, userID: userID, crypto: crypto),
              let keyWrap = NXStickerPackCrypto.wrapPackKey(key, accountKey: accountKey,
                                                            userID: userID, packID: pack.id,
                                                            crypto: crypto),
              let tokenHash = NXStickerPackCrypto.tokenHash(token, crypto: crypto) else {
            throw SyncError.noAccountKey
        }
        var expected = pack.publishedDigest == nil ? 0 : (pack.revision ?? 0)
        var sealed = NXStickerPackCrypto.sealManifest(manifest, packKey: key)
        var result: NXStickerPackUploadResult
        do {
            guard let sealed else { throw SyncError.unreadable }
            result = try await api.stickerPackUpload(packID: pack.id, bundle: sealed,
                                                     tokenHash: tokenHash, ownerKeyWrap: keyWrap,
                                                     expectedRevision: expected)
        } catch let error as APIError where error.code == "revision_conflict" {
            let entries = try await api.stickerPacksSaved()
            guard let entry = entries.first(where: { $0.packID == pack.id && $0.role == "owner" }) else {
                throw SyncError.conflict
            }
            expected = entry.revision
            guard let retryManifest = localManifest(for: pack, revision: expected + 1),
                  let retrySealed = NXStickerPackCrypto.sealManifest(retryManifest, packKey: key) else {
                throw SyncError.unreadable
            }
            manifest = retryManifest
            sealed = retrySealed
            result = try await api.stickerPackUpload(packID: pack.id, bundle: retrySealed,
                                                     tokenHash: tokenHash, ownerKeyWrap: keyWrap,
                                                     expectedRevision: expected)
        } catch let error as APIError where error.code == "pack_deleted" {
            throw SyncError.unavailable
        }
        pack.revision = result.revision
        pack.publishedDigest = signature
        pack.serverAvailable = true
        if let current = customPacks.firstIndex(where: { $0.id == pack.id }) {
            customPacks[current] = pack
        }
        persist()
        return pack
    }

    /// Импортирует расшифрованный manifest в личную коллекцию. Повторный
    /// импорт того же packID обновляет состав, а не создаёт дубликат.
    @discardableResult
    func importRemotePack(manifest raw: NXStickerPackManifest,
                          owner: Bool,
                          packKey: Data?,
                          token: String?,
                          serverAvailable: Bool) -> AndroidStickerPack? {
        guard let manifest = raw.validated(),
              manifest.stickers.allSatisfy({ NXStickerStill.valid($0.data, mime: $0.mime) }) else { return nil }
        if !owner, let owned = customPacks.first(where: { $0.id == manifest.id }) { return owned }
        let all = customPacks + savedPacks
        let previous = all.first(where: { $0.id == manifest.id })
        let previousIDs = Set(previous?.stickers.map(\.id) ?? [])
        var addedAtByID: [String: Date] = [:]
        for pack in all {
            for sticker in pack.stickers where addedAtByID[sticker.id] == nil {
                addedAtByID[sticker.id] = sticker.addedAt
            }
        }
        var stickers: [AndroidSticker] = []
        var importedIDs = Set<String>()
        for item in manifest.stickers {
            let localID = NXStickerPackCrypto.importedStickerID(packID: manifest.id, sourceID: item.id)
            let sticker = AndroidSticker(id: localID, addedAt: addedAtByID[localID] ?? Date())
            do {
                try protect(item.data, at: directory.appendingPathComponent(sticker.fileName))
            } catch {
                continue
            }
            stickers.append(sticker)
            importedIDs.insert(localID)
        }
        guard !stickers.isEmpty else { return nil }
        let complete = stickers.count == manifest.stickers.count
        let signature: Data? = {
            var copy = manifest
            copy.revision = 1
            copy.createdAt = nil
            return NXStickerPackCrypto.manifestDigest(copy)
        }()
        let imported = AndroidStickerPack(id: manifest.id,
                                          title: manifest.title,
                                          builtIn: false,
                                          stickers: stickers,
                                          createdAt: Date(timeIntervalSince1970: manifest.createdAt ?? Date().timeIntervalSince1970),
                                          author: manifest.author,
                                          authorID: manifest.authorID,
                                          revision: complete ? manifest.revision : 0,
                                          packKey: packKey,
                                          shareToken: token ?? manifest.shareToken,
                                          saved: !owner,
                                          publishedDigest: signature,
                                          serverAvailable: serverAvailable)
        if owner {
            if let index = customPacks.firstIndex(where: { $0.id == manifest.id }) {
                customPacks[index] = imported
            } else {
                customPacks.append(imported)
            }
            savedPacks.removeAll { $0.id == manifest.id }
        } else {
            if customPacks.contains(where: { $0.id == manifest.id }) {
                return customPacks.first(where: { $0.id == manifest.id })
            }
            if let index = savedPacks.firstIndex(where: { $0.id == manifest.id }) {
                savedPacks[index] = imported
            } else {
                savedPacks.append(imported)
            }
        }
        let removed = previousIDs.subtracting(importedIDs)
        if !removed.isEmpty {
            let stillKnown = Set((customPacks + savedPacks).flatMap { $0.stickers.map(\.id) })
            for id in removed where !stillKnown.contains(id) {
                favoriteIDs.removeAll { $0 == id }
                recentIDs.removeAll { $0 == id }
                try? fm.removeItem(at: directory.appendingPathComponent(id + ".bin"))
            }
        }
        persist()
        return imported
    }

    /// Сверяет личную коллекцию с аккаунтом (UserSavedPacks). Ничего не
    /// удаляет локально: набор, исчезнувший на сервере, остаётся с пометкой
    /// serverAvailable == false.
    @discardableResult
    func syncSavedPacks(api: APIClient,
                        accountSeed: Data?,
                        userID: String,
                        crypto: CryptoPrimitives) async -> Bool {
        guard !userID.isEmpty else { return false }
        guard let entries = try? await api.stickerPacksSaved() else { return false }
        let accountKey = accountSeed.flatMap {
            NXStickerPackCrypto.deriveAccountKey(seed: $0, userID: userID, crypto: crypto)
        }
        var seen = Set<String>()
        for entry in entries {
            seen.insert(entry.packID)
            let isOwner = entry.role == "owner"
            if isOwner {
                guard let localIndex = customPacks.firstIndex(where: { $0.id == entry.packID }) else {
                    guard let key = unwrapKey(entry, accountKey: accountKey, userID: userID, crypto: crypto),
                          let bundle = try? await api.stickerPackBundle(packID: entry.packID),
                          let manifest = NXStickerPackCrypto.openManifest(bundle.data, packKey: key, expectedPackID: entry.packID) else {
                        continue
                    }
                    importRemotePack(manifest: manifest, owner: true, packKey: key,
                                     token: manifest.shareToken, serverAvailable: true)
                    continue
                }
                let local = customPacks[localIndex]
                if let known = local.publishedDigest, let signature = contentSignature(for: local),
                   signature != known {
                    continue
                }
                if local.revision == entry.revision, entry.available {
                    if local.serverAvailable == false {
                        customPacks[localIndex].serverAvailable = true
                    }
                    continue
                }
                guard entry.available else {
                    customPacks[localIndex].serverAvailable = false
                    customPacks[localIndex].revision = entry.revision
                    continue
                }
                let key = local.packKey ?? unwrapKey(entry, accountKey: accountKey, userID: userID, crypto: crypto)
                guard let key,
                      let bundle = try? await api.stickerPackBundle(packID: entry.packID),
                      let manifest = NXStickerPackCrypto.openManifest(bundle.data, packKey: key, expectedPackID: entry.packID) else {
                    continue
                }
                if let revision = customPacks[localIndex].revision, revision >= manifest.revision, revision > 0 {
                    customPacks[localIndex].serverAvailable = true
                    continue
                }
                importRemotePack(manifest: manifest, owner: true, packKey: key,
                                 token: manifest.shareToken, serverAvailable: true)
            } else {
                guard let localIndex = savedPacks.firstIndex(where: { $0.id == entry.packID }) else {
                    guard entry.available,
                          let key = unwrapKey(entry, accountKey: accountKey, userID: userID, crypto: crypto),
                          let bundle = try? await api.stickerPackBundle(packID: entry.packID),
                          let manifest = NXStickerPackCrypto.openManifest(bundle.data, packKey: key, expectedPackID: entry.packID) else {
                        continue
                    }
                    importRemotePack(manifest: manifest, owner: false, packKey: key,
                                     token: manifest.shareToken, serverAvailable: true)
                    continue
                }
                if !entry.available {
                    if savedPacks[localIndex].serverAvailable != false {
                        savedPacks[localIndex].serverAvailable = false
                        savedPacks[localIndex].revision = entry.revision
                    }
                    continue
                }
                if savedPacks[localIndex].revision == entry.revision, entry.revision > 0 {
                    if savedPacks[localIndex].serverAvailable == false {
                        savedPacks[localIndex].serverAvailable = true
                    }
                    continue
                }
                let key = savedPacks[localIndex].packKey ?? unwrapKey(entry, accountKey: accountKey, userID: userID, crypto: crypto)
                guard let key,
                      let bundle = try? await api.stickerPackBundle(packID: entry.packID),
                      let manifest = NXStickerPackCrypto.openManifest(bundle.data, packKey: key, expectedPackID: entry.packID) else {
                    continue
                }
                importRemotePack(manifest: manifest, owner: false, packKey: key,
                                 token: manifest.shareToken, serverAvailable: true)
            }
        }
        for index in savedPacks.indices where !seen.contains(savedPacks[index].id) {
            if savedPacks[index].serverAvailable != false {
                savedPacks[index].serverAvailable = false
            }
        }
        for index in customPacks.indices where !seen.contains(customPacks[index].id) {
            if customPacks[index].publishedDigest != nil,
               customPacks[index].serverAvailable != false {
                customPacks[index].serverAvailable = false
            }
        }
        persist()
        return true
    }

    /// Разворачивает pack_key_wrap из записи UserSavedPacks.
    private func unwrapKey(_ entry: NXStickerPackSavedEntry,
                           accountKey: Data?,
                           userID: String,
                           crypto: CryptoPrimitives) -> Data? {
        guard let accountKey else { return nil }
        return NXStickerPackCrypto.unwrapPackKey(entry.keyWrap, accountKey: accountKey,
                                                  userID: userID, packID: entry.packID,
                                                  crypto: crypto)
    }

    // MARK: Персистентность

    private struct StickerState: Codable {
        var version: Int
        var customPacks: [AndroidStickerPack]
        var favoriteIDs: [String]
        var recentIDs: [String]
        /// Появилось в версии 3; старые state.json (v2) декодируются с nil.
        var savedPacks: [AndroidStickerPack]?
        var minePackID: String?
        var recentPublic: [String]?
    }

    private var stateURL: URL { directory.appendingPathComponent(stateFileName) }

    private func ensureDefaultPack() -> Int {
        if let index = customPacks.firstIndex(where: { $0.id == minePackID }) {
            return index
        }
        customPacks.append(AndroidStickerPack(id: minePackID, title: Self.defaultPackTitle,
                                              builtIn: false, stickers: [], createdAt: Date()))
        return customPacks.count - 1
    }

    private func load() {
        guard let data = readProtected(stateURL),
              let state = try? JSONDecoder().decode(StickerState.self, from: data) else { return }
        // Стикер без файла (чистка/переустановка) не показываем; пустой
        // пользовательский набор оставляем — в него можно добавить фото.
        // Потерянные стикеры синхронизируемого набора помечаем revision = 0:
        // при следующей синхронизации сервер отдаст набор заново.
        minePackID = state.minePackID ?? Self.defaultPackID
        recentPublic = state.recentPublic ?? []
        customPacks = state.customPacks.map { restoredPack($0, savedCollection: false) }
        savedPacks = (state.savedPacks ?? []).map { restoredPack($0, savedCollection: true) }
            .filter { pack in !customPacks.contains(where: { $0.id == pack.id }) }
        let knownIDs = Set((customPacks + savedPacks).flatMap { $0.stickers.map(\.id) })
        favoriteIDs = Self.uniqued(state.favoriteIDs.filter {
            AndroidStickerCatalog.isBuiltIn($0) || knownIDs.contains($0)
        })
        recentIDs = Self.uniqued(state.recentIDs.filter {
            AndroidStickerCatalog.isBuiltIn($0) || knownIDs.contains($0)
        })
    }

    /// Восстанавливает набор из state.json: builtIn вычисляется каталогом,
    /// стикеры без файла отбрасываются.
    private func restoredPack(_ pack: AndroidStickerPack, savedCollection: Bool) -> AndroidStickerPack {
        let isBuiltIn = pack.builtIn || AndroidStickerCatalog.isBuiltIn(pack.id)
        guard !isBuiltIn else {
            return AndroidStickerPack(id: pack.id, title: pack.title, builtIn: true,
                                      stickers: pack.stickers, createdAt: pack.createdAt)
        }
        let filtered = pack.stickers.filter {
            !$0.isBuiltIn && fm.fileExists(atPath: url(for: $0).path)
        }
        let lostStickers = filtered.count != pack.stickers.count
        let hadServerCopy = pack.shareToken != nil || pack.saved == true || pack.revision != nil
        let revision: Int? = lostStickers && hadServerCopy ? 0 : pack.revision
        return AndroidStickerPack(id: pack.id,
                                  title: pack.title,
                                  builtIn: false,
                                  stickers: filtered,
                                  createdAt: pack.createdAt,
                                  author: pack.author,
                                  authorID: pack.authorID,
                                  revision: revision,
                                  packKey: pack.packKey,
                                  shareToken: pack.shareToken,
                                  saved: savedCollection ? true : (pack.saved == true),
                                  publishedDigest: pack.publishedDigest,
                                  serverAvailable: pack.serverAvailable)
    }

    private func persist() {
        let state = StickerState(version: 4,
                                 customPacks: customPacks,
                                 favoriteIDs: favoriteIDs,
                                 recentIDs: recentIDs,
                                 savedPacks: savedPacks, minePackID: minePackID, recentPublic: recentPublic)
        do {
            let data = try JSONEncoder().encode(state)
            try protect(data, at: stateURL)
        } catch {
            NexusLog.error("sticker: состояние не сохранено: \(error.localizedDescription)")
        }
    }

    private static func uniqued(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}
