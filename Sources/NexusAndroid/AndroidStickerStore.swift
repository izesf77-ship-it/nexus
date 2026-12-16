//
//  AndroidStickerStore.swift
//  NexusAndroid
//
//  Система стикеров Android: встроенные emoji-паки + пользовательские наборы
//  из фото, избранное и недавние. Данные живут только на устройстве: в чат
//  стикер уходит обычным изображением через существующий
//  `Session.sendSticker(data:)` (MLS-конверт + медиа-E2EE), а не отдельным
//  протоколом.
//
//  Каталог встроенных паков (id, названия, порядок эмодзи, цвета фона)
//  ОБЯЗАН совпадать с iOS: ios/Nexus/Features/StickerBuiltIn.swift. Меняя
//  его, меняйте оба места. Рисует встроенные плитки Kotlin
//  (`StickerBridge`/`StickerRenderer`), потому что нативный Swift не может
//  работать с android.graphics.Bitmap.
//
//  Файлы: `nexus/stickers/<id>.png` (встроенные, генерируются лениво при
//  первом обращении) и `nexus/stickers/<id>.jpg` (пользовательские фото,
//  квадрат 512×512). Состояние — `nexus/stickers/state.json`.
//
//  Анимированных стикеров (Lottie/TGS/WebP) нет: формат статичный PNG/JPEG.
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

    /// Встроенный — сгенерированный PNG; пользовательский — JPEG из фото.
    var isBuiltIn: Bool { AndroidStickerCatalog.isBuiltIn(id) }
    var fileName: String { id + (isBuiltIn ? ".png" : ".jpg") }
}

/// Набор стикеров. `cover` — первый стикер набора (вычисляется, в JSON не
/// хранится). Встроенные наборы строятся из каталога, пользовательские
/// кодируются в state.json целиком.
struct AndroidStickerPack: Identifiable, Codable, Equatable {
    let id: String
    var title: String
    let builtIn: Bool
    var stickers: [AndroidSticker]
    var createdAt: Date

    var cover: AndroidSticker? { stickers.first }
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
    static let shared = AndroidStickerStore()

    private(set) var customPacks: [AndroidStickerPack] = []
    private(set) var favoriteIDs: [String] = []
    private(set) var recentIDs: [String] = []

    static let maxRecents = 24
    static let defaultPackID = "custom-mine"
    static let defaultPackTitle = "Мои стикеры"

    /// Все наборы: сначала встроенные, затем пользовательские.
    var packs: [AndroidStickerPack] { builtInPacks + customPacks }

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

    private let stateFileName = "state.json"
    private let directory: URL
    private let fm = FileManager.default

    /// - Parameter root: каталог файлов и state.json. nil —
    ///   `<app>/nexus/stickers` (NexusPaths.appDirectory()).
    init(root: URL? = nil) {
        if let root {
            directory = root
        } else {
            let app = (try? NexusPaths.appDirectory())
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            directory = app.appendingPathComponent("stickers", isDirectory: true)
        }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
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
        return try? Data(contentsOf: file)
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

    func sticker(withID id: String) -> AndroidSticker? {
        if let builtIn = AndroidStickerCatalog.builtInSticker(id: id) { return builtIn }
        for pack in customPacks {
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
              let index = customPacks.firstIndex(where: { $0.id == packID }) else { return false }
        customPacks[index].title = trimmed
        persist()
        return true
    }

    /// Удаляет пользовательский набор, файлы его стикеров и ссылки на них в
    /// избранном/недавних. Встроенные наборы удалить нельзя.
    @discardableResult
    func deletePack(_ packID: String) -> Bool {
        guard let index = customPacks.firstIndex(where: { $0.id == packID }) else { return false }
        let removed = customPacks.remove(at: index)
        let removedIDs = Set(removed.stickers.map(\.id))
        for sticker in removed.stickers {
            try? fm.removeItem(at: url(for: sticker))
        }
        favoriteIDs.removeAll { removedIDs.contains($0) }
        recentIDs.removeAll { removedIDs.contains($0) }
        persist()
        return true
    }

    // MARK: Стикеры

    /// Добавляет фото-стикер в пользовательский набор (квадрат 512×512 JPEG).
    /// `packID == nil` — в «Мои стикеры» (создаётся при необходимости).
    /// Встроенный набор фотографиями не наполняется — nil.
    @discardableResult
    func add(data: Data, to packID: String? = nil) -> AndroidSticker? {
        let targetID = packID ?? Self.defaultPackID
        guard !AndroidStickerCatalog.isBuiltIn(targetID) else { return nil }
        let index: Int
        if let existing = customPacks.firstIndex(where: { $0.id == targetID }) {
            index = existing
        } else if targetID == Self.defaultPackID {
            index = ensureDefaultPack()
        } else {
            return nil
        }
        guard let jpeg = NXImageTools.squareJPEG(from: data, side: 512, quality: 90) else { return nil }
        let sticker = AndroidSticker(id: UUID().uuidString.lowercased(), addedAt: Date())
        do {
            try jpeg.write(to: directory.appendingPathComponent(sticker.fileName), options: .atomic)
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

    // MARK: Персистентность

    private struct StickerState: Codable {
        var version: Int
        var customPacks: [AndroidStickerPack]
        var favoriteIDs: [String]
        var recentIDs: [String]
    }

    private var stateURL: URL { directory.appendingPathComponent(stateFileName) }

    private func ensureDefaultPack() -> Int {
        if let index = customPacks.firstIndex(where: { $0.id == Self.defaultPackID }) {
            return index
        }
        customPacks.append(AndroidStickerPack(id: Self.defaultPackID, title: Self.defaultPackTitle,
                                              builtIn: false, stickers: [], createdAt: Date()))
        return customPacks.count - 1
    }

    private func load() {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(StickerState.self, from: data) else { return }
        // Стикер без файла (чистка/переустановка) не показываем; пустой
        // пользовательский набор оставляем — в него можно добавить фото.
        customPacks = state.customPacks.map { pack in
            AndroidStickerPack(id: pack.id,
                               title: pack.title,
                               builtIn: false,
                               stickers: pack.stickers.filter {
                                   !$0.isBuiltIn && fm.fileExists(atPath: url(for: $0).path)
                               },
                               createdAt: pack.createdAt)
        }
        let customIDs = Set(customPacks.flatMap { $0.stickers.map(\.id) })
        favoriteIDs = Self.uniqued(state.favoriteIDs.filter {
            AndroidStickerCatalog.isBuiltIn($0) || customIDs.contains($0)
        })
        recentIDs = Self.uniqued(state.recentIDs.filter {
            AndroidStickerCatalog.isBuiltIn($0) || customIDs.contains($0)
        })
    }

    private func persist() {
        let state = StickerState(version: 2,
                                 customPacks: customPacks,
                                 favoriteIDs: favoriteIDs,
                                 recentIDs: recentIDs)
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: stateURL, options: .atomic)
        } catch {
            NexusLog.error("sticker: состояние не сохранено: \(error.localizedDescription)")
        }
    }

    private static func uniqued(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}
