//
//  Stickers.swift
//  NEXUS
//
//  Система стикеров на устройстве: встроенные emoji-паки (StickerBuiltIn.swift)
//  и пользовательские наборы из фото. Сервер о наборах не знает: в чат уезжает
//  обычное изображение с пометкой «стикер» через Session.sendSticker (MLS +
//  медиа-E2EE), поэтому получатель видит его без пузыря и во весь размер.
//
//  Внешний API сохранён для ChatView: `StickerPicker { sticker in ... }`,
//  `StickerStore.shared.url(for: sticker)`, `Sticker`. Ничего из этого
//  переписывать в чате не нужно: по URL отправляется файл стикера (встроенный —
//  сгенерированный PNG, пользовательский — JPEG из фото).
//
//  Персистентность:
//    * `Stickers/state.json` — пользовательские наборы, избранные и недавние
//      id, версия схемы;
//    * файлы стикеров — `Stickers/<id>.png` (встроенные, генерируются
//      лениво при первом обращении) и `Stickers/<id>.jpg` (пользовательские);
//    * старый одиночный список `stickers.v1` в UserDefaults мигрирует в
//      набор «Мои стикеры» при первом запуске новой версии.
//

import PhotosUI
import SwiftUI
import UIKit

// MARK: - Модели

struct Sticker: Identifiable, Codable, Equatable, Hashable {
    let id: String
    let addedAt: Date

    /// Встроенный стикер — всегда сгенерированный PNG; пользовательский —
    /// JPEG, записанный из выбранного фото (как в прежней версии).
    var isBuiltIn: Bool { StickerCatalog.isBuiltIn(id) }
    var fileName: String { id + (isBuiltIn ? ".png" : ".jpg") }
}

/// Набор стикеров. `cover` — первый стикер набора (вычисляется, в JSON не
/// хранится). Встроенные наборы строятся из StickerCatalog, пользовательские
/// кодируются в state.json целиком.
struct StickerPack: Identifiable, Codable, Equatable {
    /// `var`: локальный legacy-набор «Мои стикеры» получает стабильный
    /// серверный id при первой публикации (см. publishPack).
    var id: String
    var title: String
    let builtIn: Bool
    var stickers: [Sticker]
    var createdAt: Date
    /// Отображаемое имя автора набора (для чужих наборов — из manifest).
    var author: String? = nil
    /// Аккаунт создателя: по нему окно набора отличает «мой» набор от чужого.
    var authorID: String? = nil
    /// Последняя известная ревизия на сервере. nil/0 — набор ещё не был
    /// опубликован или локальная копия потеряла файлы и её нужно перечитать.
    var revision: Int? = nil
    /// Ключ шифрования bundle (32 байта). Живёт только на устройствах и в
    /// MLS-сообщении; на сервер уходит запечатанным account-ключом.
    var packKey: Data? = nil
    /// Capability-токен. Сервер хранит только его SHA-256.
    var shareToken: String? = nil
    /// true — набор сохранён из чужой коллекции (read-only в пикере).
    var saved: Bool? = nil
    /// Отпечаток последнего опубликованного состава: не даёт перезаливать
    /// bundle на каждый тап по стикеру.
    var publishedDigest: Data? = nil
    /// false — сервер сказал, что набор удалён/недоступен; локальная копия
    /// остаётся, панель показывает пометку.
    var serverAvailable: Bool? = nil

    var cover: Sticker? { stickers.first }
    var isSavedCollectionPack: Bool { saved == true }
    var isOwnedCustomPack: Bool { !builtIn && saved != true }
}

// MARK: - Хранилище

/// Хранилище наборов, избранного и недавних стикеров. Наблюдается SwiftUI
/// через @ObservedObject. Методы вызываются с главного потока (UI), тесты
/// создают отдельный экземпляр с временным каталогом.
final class StickerStore: ObservableObject {
    private(set) static var shared = StickerStore(directory:FileManager.default.temporaryDirectory.appendingPathComponent("stickers-signed-out"),defaults:UserDefaults(suiteName:"nx.stickers.none")!)
    static func bind(_ user:String?) {
        guard let user,let digest=NXMediaCipher.sha256(data:Data(user.utf8)),
              let root=try? NexusPaths.appDirectory() else {
            shared=StickerStore(directory:FileManager.default.temporaryDirectory.appendingPathComponent("stickers-signed-out"),defaults:UserDefaults(suiteName:"nx.stickers.none")!)
            return
        }
        let scope=digest.map { String(format:"%02x",$0) }.joined()
        shared=StickerStore(directory:root.appendingPathComponent("stickers-v4/"+scope),defaults:UserDefaults(suiteName:"nx.stickers."+scope)!)
    }

    /// Пользовательские наборы в порядке создания.
    @Published private(set) var customPacks: [StickerPack] = []
    /// Наборы, сохранённые из чужих сообщений/коллекций. Read-only: их
    /// состав обновляется с сервера, а не из локального фото-пикера.
    @Published private(set) var savedPacks: [StickerPack] = []
    /// id избранных стикеров в порядке добавления в избранное.
    @Published private(set) var favoriteIDs: [String] = []
    /// id недавно использованных стикеров, самые свежие — первыми.
    @Published private(set) var recentIDs: [String] = []

    static let maxRecents = 24
    static let defaultPackID = "custom-mine"
    static let defaultPackTitle = "Мои стикеры"

    /// Все наборы: сначала встроенные, затем собственные, затем сохранённые.
    var packs: [StickerPack] {
        StickerCatalog.builtInPacks.map { pack in
            StickerPack(id: pack.id,
                        title: pack.title,
                        builtIn: true,
                        stickers: pack.recipes.map {
                            Sticker(id: $0.stickerID, addedAt: StickerCatalog.builtInAddedAt)
                        },
                        createdAt: StickerCatalog.builtInAddedAt)
        } + customPacks + savedPacks
    }

    /// Совместимость с прежним API: пользовательские стикеры одним списком.
    var stickers: [Sticker] { customPacks.flatMap(\.stickers) }

    /// Избранные/недавние в виде моделей. Неизвестные id (например, стикер
    /// удалённого набора) молча пропускаются.
    var favoriteStickers: [Sticker] { favoriteIDs.compactMap { sticker(withID: $0) } }
    var recentStickers: [Sticker] { recentIDs.compactMap { sticker(withID: $0) } }

    private let legacyDefaultsKey = "stickers.v1"
    private let minePackIDKey = "sticker.minePackID"
    /// id набора «Мои стикеры». Обычно legacy `custom-mine`; после первой
    /// публикации — его серверный UUID, чтобы новые фото шли в тот же набор.
    private var minePackID: String
    private let stateFileName = "state.json"
    private let directory: URL
    private let defaults: UserDefaults
    private let renderBuiltInAssets: Bool
    private let fm = FileManager.default

    /// - Parameters:
    ///   - directory: каталог файлов и state.json. nil — Application Support/Stickers.
    ///   - defaults: только для чтения старого ключа `stickers.v1` (миграция).
    ///   - renderBuiltInAssets: false — не рисовать PNG встроенных стикеров
    ///     (нужно тестам логики, чтобы не зависеть от UIKit-рендера).
    init(directory: URL? = nil,
         defaults: UserDefaults = .standard,
         renderBuiltInAssets: Bool = true) {
        self.defaults = defaults
        self.renderBuiltInAssets = renderBuiltInAssets
        self.minePackID = defaults.string(forKey: "sticker.minePackID") ?? StickerStore.defaultPackID
        if let directory {
            self.directory = directory
        } else {
            let base = (try? fm.url(for: .applicationSupportDirectory,
                                    in: .userDomainMask,
                                    appropriateFor: nil,
                                    create: true))
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.directory = base.appendingPathComponent("Stickers", isDirectory: true)
        }
        try? fm.createDirectory(at: self.directory, withIntermediateDirectories: true)
        load()
    }

    // MARK: Файлы

    /// URL файла стикера. Для встроенного при необходимости генерирует PNG
    /// (лениво: каталог не блокирует открытие пикера рендером всех плиток).
    func url(for sticker: Sticker) -> URL {
        let file = directory.appendingPathComponent(sticker.fileName)
        if sticker.isBuiltIn, renderBuiltInAssets, !fm.fileExists(atPath: file.path) {
            _ = writeBuiltInAsset(for: sticker)
        }
        return file
    }

    @discardableResult
    private func writeBuiltInAsset(for sticker: Sticker) -> Bool {
        guard let recipe = StickerCatalog.recipe(forStickerID: sticker.id),
              let data = StickerBuiltInRenderer.pngData(for: recipe) else { return false }
        let file = directory.appendingPathComponent(sticker.fileName)
        do {
            try data.write(to: file, options: .atomic)
            return true
        } catch {
            NexusLog.error("sticker: не удалось записать встроенный стикер: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: Наборы

    func pack(withID id: String) -> StickerPack? {
        packs.first { $0.id == id }
    }

    /// Набор, которому принадлежит стикер: нужен при отправке, чтобы
    /// приложить к сообщению метаданные именно этого набора.
    func pack(containing sticker: Sticker) -> StickerPack? {
        if let builtIn = StickerCatalog.builtInPacks.first(where: {
            $0.recipes.contains { $0.stickerID == sticker.id }
        }) {
            return StickerPack(id: builtIn.id,
                               title: builtIn.title,
                               builtIn: true,
                               stickers: builtIn.recipes.map {
                                   Sticker(id: $0.stickerID, addedAt: StickerCatalog.builtInAddedAt)
                               },
                               createdAt: StickerCatalog.builtInAddedAt)
        }
        return (customPacks + savedPacks).first { pack in
            pack.stickers.contains { $0.id == sticker.id }
        }
    }

    func sticker(withID id: String) -> Sticker? {
        if let builtIn = StickerCatalog.builtInSticker(id: id) { return builtIn }
        for pack in customPacks + savedPacks {
            if let sticker = pack.stickers.first(where: { $0.id == id }) { return sticker }
        }
        return nil
    }

    /// Создаёт пустой пользовательский набор. Пустое имя — nil.
    @discardableResult
    func createPack(title: String) -> StickerPack? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var id = UUID().uuidString.lowercased()
        while pack(withID: id) != nil {
            id = UUID().uuidString.lowercased()
        }
        let pack = StickerPack(id: id, title: trimmed, builtIn: false,
                               stickers: [], createdAt: Date())
        customPacks.append(pack)
        persist()
        return pack
    }

    /// Переименовывает только пользовательский набор.
    @discardableResult
    func renamePack(_ packID: String, title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = customPacks.firstIndex(where: { $0.id == packID }) else { return false }
        customPacks[index].title = trimmed
        persist()
        return true
    }

    /// Удаляет набор из личной коллекции (свой или сохранённый) вместе с
    /// файлами его стикеров и записями в избранном/недавних. Встроенные
    /// наборы удалить нельзя; серверную копию удаляет вызывающий UI.
    @discardableResult
    func deletePack(_ packID: String) -> Bool {
        let removed: StickerPack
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
            defaults.set(fresh, forKey: minePackIDKey)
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

    /// Добавляет фото-стикер в пользовательский набор.
    ///
    /// `packID == nil` — в набор «Мои стикеры» (создаётся при необходимости):
    /// так работает прежний вызов `add(image)`. Встроенный набор нельзя
    /// наполнить фото — nil. Возвращает nil, если картинка не прочиталась или
    /// набор не найден.
    @discardableResult
    func add(_ image: UIImage, to packID: String? = nil) -> Sticker? {
        let targetID = packID ?? minePackID
        guard !StickerCatalog.isBuiltIn(targetID) else { return nil }
        let index: Int
        if let existing = customPacks.firstIndex(where: { $0.id == targetID }) {
            index = existing
        } else if targetID == minePackID {
            index = ensureDefaultPack()
        } else {
            return nil
        }
        guard let square = MediaImport.square(image),
              let data = square.jpegData(compressionQuality: 0.9) else { return nil }
        let sticker = Sticker(id: UUID().uuidString.lowercased(), addedAt: Date())
        do {
            try data.write(to: directory.appendingPathComponent(sticker.fileName), options: [.atomic,.completeFileProtection])
        } catch {
            return nil
        }
        customPacks[index].stickers.insert(sticker, at: 0)
        persist()
        return sticker
    }

    /// Удаляет пользовательский стикер из его набора, файл и записи
    /// избранного/недавних. Встроенный стикер не удаляется.
    func remove(_ sticker: Sticker) {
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

    /// Убирает стикер из конкретного набора (то же, что remove: стикер
    /// принадлежит ровно одному набору). Нужен для явности вызова из UI.
    func remove(_ sticker: Sticker, fromPack packID: String) {
        guard let index = customPacks.firstIndex(where: { $0.id == packID }),
              customPacks[index].stickers.contains(where: { $0.id == sticker.id }) else { return }
        remove(sticker)
    }

    // MARK: Избранное и недавние

    func isFavorite(_ sticker: Sticker) -> Bool {
        favoriteIDs.contains(sticker.id)
    }

    /// Добавляет/убирает стикер из избранного. Неизвестный id игнорируется.
    func toggleFavorite(_ sticker: Sticker) {
        guard self.sticker(withID: sticker.id) != nil else { return }
        if let index = favoriteIDs.firstIndex(of: sticker.id) {
            favoriteIDs.remove(at: index)
        } else {
            favoriteIDs.insert(sticker.id, at: 0)
        }
        persist()
    }

    /// Отмечает использование стикера (выбор в пикере): свежий — первым,
    /// без дублей, не длиннее maxRecents.
    func recordUse(_ sticker: Sticker) {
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
    func localManifest(for pack: StickerPack, revision: Int) -> NXStickerPackManifest? {
        guard !pack.builtIn, pack.saved != true else { return nil }
        guard let token = pack.shareToken, token.count >= NXStickerPackLimits.minTokenLength else { return nil }
        var items: [NXStickerPackItem] = []
        for sticker in pack.stickers where !sticker.isBuiltIn {
            let file = url(for: sticker)
            guard let data = try? Data(contentsOf: file), !data.isEmpty,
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
    func contentSignature(for pack: StickerPack) -> Data? {
        guard let manifest = localManifest(for: pack, revision: 1) else { return nil }
        return NXStickerPackCrypto.contentDigest(manifest)
    }

    /// Ссылка набора для MLS-сообщения (для встроенного — только состав).
    func packRef(for pack: StickerPack) -> NXStickerPackRef? {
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

    /// Публикует (или обновляет) пользовательский набор на сервере и
    /// возвращает актуальную локальную копию. Неизменённый набор не
    /// перезаливается: сравнивается отпечаток состава.
    ///
    /// - Parameters:
    ///   - accountSeed: seed аккаунта (для запечатывания packKey на сервер).
    ///     nil — синхронизация с аккаунтом невозможна, публикация не идёт.
    @discardableResult
    func publishPack(_ packID: String,
                     api: APIClient,
                     accountSeed: Data?,
                     userID: String,
                     author: String?,
                     crypto: CryptoPrimitives) async throws -> StickerPack {
        guard let index = customPacks.firstIndex(where: { $0.id == packID }) else {
            throw SyncError.notOwner
        }
        var pack = customPacks[index]
        guard !pack.builtIn else { throw SyncError.notOwner }
        // «Мои стикеры» исторически имеют локальный id custom-mine; сервер
        // такой id не принимает. При первой публикации назначаем стабильный
        // UUID и запоминаем его как id «Моих стикеров», чтобы следующие фото
        // попадали в тот же серверный набор.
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
                defaults.set(fresh, forKey: minePackIDKey)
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
        // Сохраняем сгенерированные ключ/токен сразу: даже если сеть упадёт,
        // повторная попытка использует тот же packID и тот же ключ.
        customPacks[index] = pack
        persist()

        guard var manifest = localManifest(for: pack, revision: (pack.revision ?? 0) + 1),
              let signature = NXStickerPackCrypto.contentDigest(manifest) else {
            throw SyncError.unreadable
        }
        // Уже опубликовано и с тех пор не менялось — сеть не нужна.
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
        // expectedRevision == 0 создаёт набор; иначе обновляет известную
        // ревизию. При конфликте перечитываем ревизию с сервера и повторяем.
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
        // После успеха локальная ревизия равна серверной, отпечаток — тот,
        // что реально уехал (ревизия в отпечаток не входит).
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
    ///
    /// Локальные id стикеров детерминированы (packID + исходный id), поэтому
    /// одно и то же содержимое на iOS и Android получает одинаковые id, а
    /// неизменённые стикеры сохраняют избранное/недавние.
    @discardableResult
    func importRemotePack(manifest raw: NXStickerPackManifest,
                          owner: Bool,
                          packKey: Data?,
                          token: String?,
                          serverAvailable: Bool) -> StickerPack? {
        guard let manifest = raw.validated() else { return nil }
        let all = customPacks + savedPacks
        let previous = all.first(where: { $0.id == manifest.id })
        let previousIDs = Set(previous?.stickers.map(\.id) ?? [])
        var addedAtByID: [String: Date] = [:]
        for pack in all {
            for sticker in pack.stickers where addedAtByID[sticker.id] == nil {
                addedAtByID[sticker.id] = sticker.addedAt
            }
        }
        var stickers: [Sticker] = []
        var importedIDs = Set<String>()
        for item in manifest.stickers {
            let localID = NXStickerPackCrypto.importedStickerID(packID: manifest.id, sourceID: item.id)
            let sticker = Sticker(id: localID, addedAt: addedAtByID[localID] ?? Date())
            do {
                try item.data.write(to: directory.appendingPathComponent(sticker.fileName), options: [.atomic,.completeFileProtection])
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
        let imported = StickerPack(id: manifest.id,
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
            // Свой набор с тем же id уже есть — чужую копию не подменяем и не
            // плодим дубликат.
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
                try? fm.removeItem(at: directory.appendingPathComponent(id + ".jpg"))
            }
        }
        persist()
        return imported
    }

    /// Сверяет личную коллекцию с аккаунтом (UserSavedPacks): подтягивает
    /// собственные наборы на новое устройство и обновления чужих сохранённых
    /// наборов. Ничего не удаляет локально: если набор исчез на сервере,
    /// копия остаётся с пометкой serverAvailable == false.
    ///
    /// Вызывается при открытии панели стикеров (и после входа на другом
    /// устройстве панель показывает уже сохранённые наборы).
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
                    // Своего набора на этом устройстве ещё нет: забираем bundle
                    // и кладём в собственные наборы (можно редактировать).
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
                // Незалитые локальные правки не перетираем серверной версией.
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
        // Локальные сохранённые наборы, которых нет в списке аккаунта, были
        // удалены на сервере/на другом устройстве: копию не теряем, помечаем.
        for index in savedPacks.indices where !seen.contains(savedPacks[index].id) {
            if savedPacks[index].serverAvailable != false {
                savedPacks[index].serverAvailable = false
            }
        }
        for index in customPacks.indices where !seen.contains(customPacks[index].id) {
            // Локальный набор без серверной копии — норма (ещё не публиковали).
            // А вот опубликованный и пропавший из аккаунта — помечаем.
            if customPacks[index].publishedDigest != nil,
               customPacks[index].serverAvailable != false {
                customPacks[index].serverAvailable = false
            }
        }
        persist()
        return true
    }

    /// Разворачивает pack_key_wrap из записи UserSavedPacks. nil — нет seed
    /// или запись повреждена/принадлежит другому аккаунту.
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
        var customPacks: [StickerPack]
        var favoriteIDs: [String]
        var recentIDs: [String]
        /// Появилось в версии 3. Старые state.json (v2) декодируются с nil:
        /// сохранённых наборов тогда просто не было.
        var savedPacks: [StickerPack]?
    }

    private var stateURL: URL { directory.appendingPathComponent(stateFileName) }

    private func ensureDefaultPack() -> Int {
        if let index = customPacks.firstIndex(where: { $0.id == minePackID }) {
            return index
        }
        customPacks.append(StickerPack(id: minePackID, title: Self.defaultPackTitle,
                                       builtIn: false, stickers: [], createdAt: Date()))
        return customPacks.count - 1
    }

    private func load() {
        if let data = try? Data(contentsOf: stateURL),
           let state = try? JSONDecoder().decode(StickerState.self, from: data) {
            // Пользовательский стикер без файла (переустановка/чистка) не
            // показываем: иначе в сетке будет пустая клетка. Пустой набор
            // оставляем — в него можно добавить фото. Потерянные стикеры
            // сохранённого/синхронизируемого набора помечаем revision = 0:
            // при следующей синхронизации сервер отдаст набор заново.
            customPacks = state.customPacks.map { restoredPack($0, savedCollection: false) }
            savedPacks = (state.savedPacks ?? []).map { restoredPack($0, savedCollection: true) }
                .filter { pack in !customPacks.contains(where: { $0.id == pack.id }) }
            let knownIDs = Set((customPacks + savedPacks).flatMap { $0.stickers.map(\.id) })
            favoriteIDs = Self.uniqued(state.favoriteIDs.filter {
                StickerCatalog.isBuiltIn($0) || knownIDs.contains($0)
            })
            recentIDs = Self.uniqued(state.recentIDs.filter {
                StickerCatalog.isBuiltIn($0) || knownIDs.contains($0)
            })
            return
        }
        migrateLegacyStickers()
    }

    /// Восстанавливает набор из state.json: builtIn всегда вычисляется
    /// каталогом, а не доверяется файлу; стикеры без файла отбрасываются.
    private func restoredPack(_ pack: StickerPack, savedCollection: Bool) -> StickerPack {
        let isBuiltIn = pack.builtIn || StickerCatalog.isBuiltIn(pack.id)
        guard !isBuiltIn else {
            return StickerPack(id: pack.id, title: pack.title, builtIn: true,
                               stickers: pack.stickers, createdAt: pack.createdAt)
        }
        let filtered = pack.stickers.filter {
            !$0.isBuiltIn && fm.fileExists(atPath: url(for: $0).path)
        }
        let lostStickers = filtered.count != pack.stickers.count
        let hadServerCopy = pack.shareToken != nil || pack.saved == true || pack.revision != nil
        let revision: Int? = lostStickers && hadServerCopy ? 0 : pack.revision
        return StickerPack(id: pack.id,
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

    /// Старая версия хранила один список фото-стикеров в UserDefaults
    /// (`stickers.v1`). Переносим его в набор «Мои стикеры», сохраняя id и
    /// файлы `<id>.jpg`; после успешной миграции старый ключ удаляем.
    private func migrateLegacyStickers() {
        guard let data = defaults.data(forKey: legacyDefaultsKey),
              let legacy = try? JSONDecoder().decode([Sticker].self, from: data) else { return }
        let existing = legacy.filter {
            !$0.isBuiltIn && fm.fileExists(atPath: url(for: $0).path)
        }
        if !existing.isEmpty {
            customPacks = [StickerPack(id: minePackID, title: Self.defaultPackTitle,
                                       builtIn: false, stickers: existing, createdAt: Date())]
            persist()
        }
        defaults.removeObject(forKey: legacyDefaultsKey)
    }

    private func persist() {
        let state = StickerState(version: 3,
                                 customPacks: customPacks,
                                 favoriteIDs: favoriteIDs,
                                 recentIDs: recentIDs,
                                 savedPacks: savedPacks)
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: stateURL, options: [.atomic,.completeFileProtection])
        } catch {
            NexusLog.error("sticker: состояние не сохранено: \(error.localizedDescription)")
        }
    }

    private static func uniqued(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}

// MARK: - Пикер

/// Сетка стикеров в композере.
///
/// Главный экран: избранное, недавние и все наборы (встроенные emoji-паки +
/// пользовательские). Внутри набора: выбор по тапу, добавление фото (только
/// пользовательский набор), переименование/удаление набора, удаление и
/// «в избранное» для стикера — по долгому нажатию.
///
/// Внешний API не изменился: `StickerPicker { sticker in ... }` отдаёт Sticker,
/// файл которого доступен через `StickerStore.shared.url(for:)`.
struct StickerPicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = StickerStore.shared

    let onPick: (Sticker) -> Void
    /// Синхронизация коллекции с аккаунтом (UserSavedPacks). Вызывается при
    /// открытии панели: после входа на другом устройстве наборы уже здесь.
    let onSync: (() async -> Void)?
    /// Удаление набора из коллекции с серверной частью. Возвращает false,
    /// если сервер отказал; локальная копия тогда остаётся.
    let onDeletePack: ((StickerPack) async -> Bool)?

    @State private var path: [String]
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var photoTargetPackID: String?
    @State private var showPhotoPicker = false
    @State private var editorRequest: StickerPackEditorRequest?
    @State private var pendingDeletePackID: String?
    @State private var errorMessage: String?

    private let columns = [GridItem(.adaptive(minimum: 80), spacing: 10)]

    init(initialPackID: String? = nil,
         onSync: (() async -> Void)? = nil,
         onDeletePack: ((StickerPack) async -> Bool)? = nil,
         onPick: @escaping (Sticker) -> Void) {
        self.onSync = onSync
        self.onDeletePack = onDeletePack
        self.onPick = onPick
        _path = State(initialValue: initialPackID.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            home
                .navigationTitle("Стикеры")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: String.self) { packID in
                    StickerPackDetail(packID: packID,
                                      store: store,
                                      onPick: pick,
                                      onAddPhoto: { id in beginAddPhoto(to: id) },
                                      onRename: { id in editorRequest = StickerPackEditorRequest(kind: .rename(id)) },
                                      onRequestDelete: { id in pendingDeletePackID = id })
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Закрыть") { dismiss() }
                            .foregroundStyle(NXColor.textSecondary)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button {
                                editorRequest = StickerPackEditorRequest(kind: .create)
                            } label: {
                                Label("Новый набор", systemImage: "plus")
                            }
                            Button {
                                beginAddPhoto(to: nil)
                            } label: {
                                Label("Стикер из фото", systemImage: "photo")
                            }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(NXColor.accent)
                        }
                    }
                }
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 10, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            let target = photoTargetPackID
            photoItems = []
            Task { @MainActor in
                for item in items.reversed() where store === StickerStore.shared { await addPhoto(from:item,to:target) }
            }
        }
        .sheet(item: $editorRequest) { request in
            StickerPackEditor(request: request, store: store) { createdID in
                path.append(createdID)
            }
        }
        .task {
            // Синхронизация не блокирует панель: локальные наборы видны сразу,
            // серверные подтягиваются и обновляют список по мере готовности.
            await onSync?()
        }
        .confirmationDialog("Удалить набор?",
                            isPresented: Binding(get: { pendingDeletePackID != nil },
                                                 set: { if !$0 { pendingDeletePackID = nil } }),
                            titleVisibility: .visible) {
            Button("Удалить набор и стикеры", role: .destructive) {
                if let id = pendingDeletePackID { deletePack(id) }
                pendingDeletePackID = nil
            }
            Button("Отмена", role: .cancel) { pendingDeletePackID = nil }
        } message: {
            Text(deleteDialogMessage)
        }
        .alert("NEXUS", isPresented: Binding(get: { errorMessage != nil },
                                             set: { if !$0 { errorMessage = nil } })) {
            Button("Хорошо", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: Главный экран

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !store.favoriteStickers.isEmpty {
                    stickerStrip(title: "Избранное", stickers: store.favoriteStickers)
                }
                if !store.recentStickers.isEmpty {
                    stickerStrip(title: "Недавние", stickers: store.recentStickers)
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("Наборы")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(NXColor.textSecondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                        ForEach(store.packs) { pack in
                            packCard(pack)
                        }
                    }
                    Text("Стикеры уходят в чат обычными изображениями через MLS/E2EE. Анимированных стикеров нет.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(NXColor.textTertiary)
                        .padding(.top, 2)
                }
            }
            .padding(14)
        }
        .background(NXColor.bg)
    }

    private func stickerStrip(title: String, stickers: [Sticker]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(NXColor.textSecondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(stickers) { sticker in
                        stickerButton(sticker, size: 64)
                    }
                }
                .padding(.vertical, 1)
            }
        }
    }

    private func stickerButton(_ sticker: Sticker, size: CGFloat) -> some View {
        Button {
            pick(sticker)
        } label: {
            StickerImage(url: store.url(for: sticker), size: size)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            favoriteButton(sticker)
            if !sticker.isBuiltIn {
                deleteStickerButton(sticker)
            }
        }
    }

    @ViewBuilder
    private func packCard(_ pack: StickerPack) -> some View {
        let card = Button {
            path.append(pack.id)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(NXColor.field)
                    if let cover = pack.cover {
                        StickerImage(url: store.url(for: cover), size: 76)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 22))
                            .foregroundStyle(NXColor.textTertiary)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 88)
                Text(pack.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .lineLimit(1)
                Text(packSummary(pack))
                    .font(.system(size: 11))
                    .foregroundStyle(NXColor.textTertiary)
            }
            .padding(10)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)

        if pack.builtIn {
            card
        } else {
            card.contextMenu {
                Button(role: .destructive) {
                    pendingDeletePackID = pack.id
                } label: {
                    Label(pack.isSavedCollectionPack ? "Удалить из коллекции" : "Удалить набор",
                          systemImage: "trash")
                }
            }
        }
    }

    private var deleteDialogMessage: String {
        guard let id = pendingDeletePackID, let pack = store.pack(withID: id) else {
            return "Стикеры набора будут удалены с устройства. Уже отправленные в чат сообщения останутся."
        }
        if pack.isSavedCollectionPack {
            return "Набор исчезнет из вашей коллекции на всех устройствах. У автора и других получателей он останется."
        }
        return "Набор и его стикеры будут удалены с устройства и из аккаунта. Уже отправленные в чат сообщения останутся."
    }

    private func packSummary(_ pack: StickerPack) -> String {
        if pack.builtIn { return "Встроенный · \(pack.stickers.count)" }
        if pack.serverAvailable == false { return "Недоступен на сервере · \(pack.stickers.count)" }
        if pack.isSavedCollectionPack { return "Сохранённый · \(pack.stickers.count)" }
        return "\(pack.stickers.count) стикеров"
    }

    @ViewBuilder
    private func favoriteButton(_ sticker: Sticker) -> some View {
        Button {
            store.toggleFavorite(sticker)
            Haptics.tap()
        } label: {
            Label(store.isFavorite(sticker) ? "Убрать из избранного" : "В избранное",
                  systemImage: store.isFavorite(sticker) ? "star.slash" : "star")
        }
    }

    @ViewBuilder
    private func deleteStickerButton(_ sticker: Sticker) -> some View {
        Button(role: .destructive) {
            store.remove(sticker)
            Haptics.tap()
        } label: {
            Label("Удалить стикер", systemImage: "trash")
        }
    }

    // MARK: Действия

    private func pick(_ sticker: Sticker) {
        Haptics.tap()
        store.recordUse(sticker)
        onPick(sticker)
        dismiss()
    }

    private func beginAddPhoto(to packID: String?) {
        photoTargetPackID = packID
        showPhotoPicker = true
    }

    @MainActor
    private func addPhoto(from item: PhotosPickerItem, to packID: String?) async {
        do {
            guard let input = try await item.loadTransferable(type: NXStickerInput.self),
                  let image = NXStickerRaster(input.bytes,importingPhoto:true)?.image(), store === StickerStore.shared else {
                errorMessage = "Не удалось прочитать выбранное фото"
                return
            }
            if store.add(image, to: packID) == nil {
                errorMessage = "Не удалось сохранить стикер"
            } else {
                Haptics.success()
            }
        } catch {
            errorMessage = "Не удалось загрузить фото: \(error.localizedDescription)"
        }
    }

    private func deletePack(_ packID: String) {
        guard let pack = store.pack(withID: packID) else { return }
        path.removeAll { $0 == packID }
        Haptics.tap()
        if let onDeletePack {
            Task { @MainActor in
                if !(await onDeletePack(pack)) {
                    errorMessage = "Не удалось удалить набор с сервера. Проверьте соединение."
                }
            }
        } else if !pack.builtIn {
            _ = store.deletePack(packID)
        }
    }
}

// MARK: - Редактор набора (создание/переименование)

private struct StickerPackEditorRequest: Identifiable {
    enum Kind {
        case create
        case rename(String)
    }

    let id = UUID()
    let kind: Kind
}

private struct StickerPackEditor: View {
    let request: StickerPackEditorRequest
    @ObservedObject var store: StickerStore
    let onCreated: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var error: String?

    init(request: StickerPackEditorRequest,
         store: StickerStore,
         onCreated: @escaping (String) -> Void) {
        self.request = request
        self.store = store
        self.onCreated = onCreated
        switch request.kind {
        case .create:
            _title = State(initialValue: "")
        case .rename(let id):
            _title = State(initialValue: store.pack(withID: id)?.title ?? "")
        }
    }

    private var isRename: Bool {
        if case .rename = request.kind { return true }
        return false
    }

    private var trimmed: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Название набора", text: $title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .padding(.horizontal, 14)
                    .frame(height: 50)
                    .background(NXColor.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                Text(isRename ? "Новое имя появится в списке наборов."
                              : "Пустой набор можно наполнить стикерами из фото.")
                    .font(.system(size: 12))
                    .foregroundStyle(NXColor.textTertiary)
                if let error {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(NXColor.danger)
                }
                Spacer()
            }
            .padding(18)
            .background(NXColor.bg.ignoresSafeArea())
            .navigationTitle(isRename ? "Переименовать набор" : "Новый набор")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isRename ? "Сохранить" : "Создать") { save() }
                        .font(.system(size: 15, weight: .semibold))
                        .disabled(trimmed.isEmpty)
                }
            }
        }
    }

    private func save() {
        switch request.kind {
        case .create:
            guard let pack = store.createPack(title: title) else {
                error = "Введите название набора"
                return
            }
            onCreated(pack.id)
            dismiss()
        case .rename(let id):
            guard store.renamePack(id, title: title) else {
                error = "Не удалось переименовать набор"
                return
            }
            Haptics.tap()
            dismiss()
        }
    }
}

// MARK: - Экран набора

private struct StickerPackDetail: View {
    let packID: String
    @ObservedObject var store: StickerStore
    let onPick: (Sticker) -> Void
    let onAddPhoto: (String) -> Void
    let onRename: (String) -> Void
    let onRequestDelete: (String) -> Void

    private let columns = [GridItem(.adaptive(minimum: 80), spacing: 10)]

    var body: some View {
        Group {
            if let pack = store.pack(withID: packID) {
                content(pack)
            } else {
                Text("Набор не найден")
                    .font(.system(size: 14))
                    .foregroundStyle(NXColor.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(NXColor.bg)
            }
        }
    }

    private func content(_ pack: StickerPack) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if pack.serverAvailable == false {
                    Label("Набор удалён или недоступен на сервере. Копия на устройстве сохранена.",
                          systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(NXColor.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(NXColor.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                LazyVGrid(columns: columns, spacing: 12) {
                    if pack.isOwnedCustomPack {
                        addTile(pack)
                    }
                    ForEach(pack.stickers) { sticker in
                        cell(sticker, editable: pack.isOwnedCustomPack)
                    }
                }
                if pack.stickers.isEmpty {
                    Text(pack.isOwnedCustomPack
                         ? "В наборе пока нет стикеров. Добавьте фото — оно обрежется в квадрат 512×512 и останется на устройстве."
                         : "В наборе пока нет стикеров.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(NXColor.textTertiary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 18)
                        .padding(.top, 6)
                }
            }
            .padding(14)
        }
        .background(NXColor.bg)
        .navigationTitle(pack.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if pack.isOwnedCustomPack || pack.isSavedCollectionPack {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        if pack.isOwnedCustomPack {
                            Button {
                                onAddPhoto(pack.id)
                            } label: {
                                Label("Добавить из фото", systemImage: "photo")
                            }
                            Button {
                                onRename(pack.id)
                            } label: {
                                Label("Переименовать", systemImage: "pencil")
                            }
                        }
                        Button(role: .destructive) {
                            onRequestDelete(pack.id)
                        } label: {
                            Label(pack.isSavedCollectionPack ? "Удалить из коллекции" : "Удалить набор",
                                  systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(NXColor.accent)
                    }
                }
            }
        }
    }

    private func addTile(_ pack: StickerPack) -> some View {
        Button {
            onAddPhoto(pack.id)
        } label: {
            VStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .medium))
                Text("Из фото")
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(NXColor.accent)
            .frame(width: 80, height: 80)
            .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(NXColor.accent.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .buttonStyle(.plain)
    }

    private func cell(_ sticker: Sticker, editable: Bool) -> some View {
        Button {
            onPick(sticker)
        } label: {
            StickerImage(url: store.url(for: sticker), size: 80)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                store.toggleFavorite(sticker)
                Haptics.tap()
            } label: {
                Label(store.isFavorite(sticker) ? "Убрать из избранного" : "В избранное",
                      systemImage: store.isFavorite(sticker) ? "star.slash" : "star")
            }
            if editable && !sticker.isBuiltIn {
                Button(role: .destructive) {
                    store.remove(sticker, fromPack: packID)
                    Haptics.tap()
                } label: {
                    Label("Удалить стикер", systemImage: "trash")
                }
            }
        }
    }
}

// MARK: - Окно набора из сообщения

/// Окно, которое открывается по тапу на стикер: название, автор, превью
/// состава и кнопка «Добавить набор». Если набор уже в коллекции — состояние
/// «Добавлен» с удалением и переходом в панель стикеров.
///
/// Получатель видит превью по токену из MLS-сообщения (сервер требует и
/// сессию, и токен), а после «Добавить» набор попадает в UserSavedPacks и
/// становится доступен на всех устройствах аккаунта.
struct StickerPackSheet: View {
    let ref: NXStickerPackRef
    let api: APIClient
    let accountSeed: Data?
    let userID: String
    let crypto: CryptoPrimitives
    /// Переход в панель стикеров на этом наборе (опционально).
    var onOpenCollection: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = StickerStore.shared

    @State private var manifest: NXStickerPackManifest?
    @State private var loading = false
    @State private var working = false
    @State private var errorMessage: String?
    @State private var confirmRemove = false

    private let columns = [GridItem(.adaptive(minimum: 76), spacing: 10)]

    private var cleanRef: NXStickerPackRef? { ref.validated() }
    private var localPack: StickerPack? { store.pack(withID: ref.id) }
    private var isAdded: Bool { localPack != nil }

    private var title: String {
        localPack?.title ?? manifest?.title ?? ref.title
    }

    private var authorName: String? {
        let value = localPack?.author ?? manifest?.author ?? ref.author
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private var authorID: String? {
        localPack?.authorID ?? manifest?.authorID ?? ref.authorID
    }

    private var stickerCount: Int {
        localPack?.stickers.count ?? manifest?.stickers.count ?? ref.stickerIDs.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    previews
                    if let errorMessage {
                        message(errorMessage, systemImage: "exclamationmark.circle")
                    }
                    actions
                }
                .padding(16)
            }
            .background(NXColor.bg.ignoresSafeArea())
            .navigationTitle("Набор стикеров")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
        }
        .task(id: ref.id) {
            await loadIfNeeded()
        }
        .confirmationDialog("Убрать набор из коллекции?",
                            isPresented: $confirmRemove,
                            titleVisibility: .visible) {
            Button("Убрать", role: .destructive) {
                Task { await removeLocalPack() }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Набор исчезнет из вашей коллекции на всех устройствах. У автора и других получателей он останется.")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(NXColor.field)
                if let cover = localPack?.cover {
                    StickerImage(url: store.url(for: cover), size: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else if let first = manifest?.stickers.first, let image = UIImage(data: first.data) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 22))
                        .foregroundStyle(NXColor.textTertiary)
                }
            }
            .frame(width: 64, height: 64)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(NXColor.text)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if authorID == userID, !userID.isEmpty {
                    Text("Ваш набор")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(NXColor.accent)
                } else if let authorName {
                    Text("Автор: \(authorName)")
                        .font(.system(size: 13))
                        .foregroundStyle(NXColor.textSecondary)
                        .lineLimit(1)
                }
                Text(ref.builtIn ? "Встроенный набор · \(stickerCount) стикеров"
                                 : "\(stickerCount) стикеров")
                    .font(.system(size: 11.5))
                    .foregroundStyle(NXColor.textTertiary)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var previews: some View {
        if let localPack, !localPack.stickers.isEmpty {
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(localPack.stickers.prefix(40)) { sticker in
                    StickerImage(url: store.url(for: sticker), size: 76)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        } else if let manifest, !manifest.stickers.isEmpty {
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(manifest.stickers.prefix(40), id: \.id) { item in
                    StickerBytesImage(data: item.data, size: 76)
                }
            }
        } else if loading {
            HStack {
                Spacer()
                ProgressView().tint(NXColor.accent)
                Spacer()
            }
            .padding(.vertical, 24)
        } else if !ref.builtIn {
            Text("Превью появятся, когда набор загрузится с сервера.")
                .font(.system(size: 12.5))
                .foregroundStyle(NXColor.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var actions: some View {
        if isAdded {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(NXColor.accent)
                Text("Добавлен")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                Spacer()
            }
            if let onOpenCollection {
                Button {
                    let id = ref.id
                    dismiss()
                    onOpenCollection(id)
                } label: {
                    Label("Открыть в стикерах", systemImage: "square.grid.2x2")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(NXColor.accentText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(NXColor.accentSolid, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            if localPack?.isSavedCollectionPack == true {
                Button(role: .destructive) {
                    confirmRemove = true
                } label: {
                    Label("Удалить из коллекции", systemImage: "trash")
                        .font(.system(size: 14, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .foregroundStyle(NXColor.danger)
            }
        } else {
            if canAdd {
                Button {
                    Task { await addPack() }
                } label: {
                    HStack(spacing: 8) {
                        if working || loading {
                            ProgressView().tint(NXColor.accentText)
                        }
                        Text(loading ? "Загружаем…" : (working ? "Сохраняем…" : "Добавить набор"))
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(NXColor.accentText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(NXColor.accentSolid, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(working || loading)
            } else {
                message("Набор недоступен для сохранения: отправитель не опубликовал его.", systemImage: "icloud.slash")
            }
        }
    }

    private var canAdd: Bool {
        guard let clean = cleanRef, !clean.builtIn else { return false }
        return clean.key != nil && clean.token != nil
    }

    private func message(_ text: String, systemImage: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
            Text(text)
                .font(.system(size: 12.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(NXColor.textSecondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NXColor.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @MainActor
    private func loadIfNeeded() async {
        if localPack != nil { return }
        guard let clean = cleanRef, !clean.builtIn,
              let key = clean.key, let token = clean.token else { return }
        loading = true
        defer { loading = false }
        do {
            let bundle = try await api.stickerPackBundle(packID: clean.id, token: token)
            guard let opened = NXStickerPackCrypto.openManifest(bundle.data,
                                                                packKey: key,
                                                                expectedPackID: clean.id) else {
                errorMessage = "Не удалось расшифровать набор"
                return
            }
            manifest = opened
            errorMessage = nil
        } catch let error as APIError where error.code == "not_found" {
            errorMessage = "Набор недоступен на сервере"
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = "Не удалось загрузить набор. Нажмите «Добавить набор», чтобы повторить попытку."
        }
    }

    @MainActor
    private func addPack() async {
        guard !working, !loading, localPack == nil else { return }
        errorMessage = nil
        guard let clean = cleanRef, let key = clean.key, let token = clean.token else {
            errorMessage = "Набор недоступен для сохранения"
            return
        }
        working = true
        defer { working = false }
        do {
            var loaded = manifest
            if loaded == nil {
                let bundle = try await api.stickerPackBundle(packID: clean.id, token: token)
                guard let opened = NXStickerPackCrypto.openManifest(bundle.data,
                                                                    packKey: key,
                                                                    expectedPackID: clean.id) else {
                    errorMessage = "Не удалось расшифровать набор"
                    return
                }
                loaded = opened
                manifest = opened
            }
            guard let manifest = loaded, manifest.id == clean.id else {
                errorMessage = "Набор повреждён"
                return
            }
            guard let seed = accountSeed,
                  let accountKey = NXStickerPackCrypto.deriveAccountKey(seed: seed, userID: userID, crypto: crypto),
                  let keyWrap = NXStickerPackCrypto.wrapPackKey(key, accountKey: accountKey,
                                                                userID: userID, packID: clean.id,
                                                                crypto: crypto) else {
                errorMessage = StickerStore.SyncError.noAccountKey.errorDescription
                return
            }
            // Сначала фиксируем набор в аккаунте, затем импортируем локально:
            // если сервер отказал, коллекция не разойдётся с аккаунтом.
            let result = try await api.stickerPackSave(packID: clean.id, token: token, keyWrap: keyWrap)
            guard store.importRemotePack(manifest: manifest,
                                         owner: result.role == "owner",
                                         packKey: key,
                                         token: token,
                                         serverAvailable: true) != nil else {
                errorMessage = "Не удалось сохранить набор на устройстве"
                return
            }
            errorMessage = nil
            Haptics.success()
        } catch let error as APIError {
            if error.code == "not_found" {
                errorMessage = "Набор больше недоступен на сервере"
            } else {
                errorMessage = error.errorDescription ?? "Не удалось сохранить набор"
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "Не удалось сохранить набор"
        }
    }

    @MainActor
    private func removeLocalPack() async {
        guard let pack = localPack, !working else { return }
        working = true
        defer { working = false }
        do {
            if pack.isSavedCollectionPack {
                try await api.stickerPackRemoveSaved(packID: pack.id)
            } else if pack.packKey != nil {
                try await api.stickerPackDelete(packID: pack.id)
            }
            _ = store.deletePack(pack.id)
            manifest = nil
            Haptics.tap()
        } catch let error as APIError where error.code == "not_found" {
            // Сервер уже не знает набор — убираем локальную копию.
            _ = store.deletePack(pack.id)
            manifest = nil
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "Не удалось удалить набор"
        }
    }
}

/// Превью стикера из байтов manifest до сохранения набора.
private struct StickerBytesImage: View {
    let data: Data
    let size: CGFloat

    var body: some View {
        Group {
            if let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(NXColor.field)
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

extension View {
    /// Тап по стикеру с метаданными набора открывает окно набора. Для
    /// вложений без метаданных (старые стикеры, фото, видео) модификатор
    /// ничего не добавляет — существующие жесты не меняются.
    @ViewBuilder
    func nxStickerPackTap(_ ref: NXStickerPackRef?,
                          action: @escaping (NXStickerPackRef) -> Void) -> some View {
        if let ref {
            self
                .contentShape(Rectangle())
                .onTapGesture { action(ref) }
        } else {
            self
        }
    }
}

// MARK: - Картинки

/// Локальная картинка стикера. Файл маленький (512²), поэтому декодируем на
/// месте и не ходим в сетевой кеш.
struct StickerImage: View {
    let url: URL
    let size: CGFloat

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(NXColor.field)
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .task(id: url) {
            image = UIImage(contentsOfFile: url.path)
        }
    }
}

/// Стикер в переписке: без пузыря, крупно, с временем в углу.
///
/// Входящие и история идут прежним путём: медиа-дескриптор с kind == .sticker
/// лежит в MLS-конверте и кэше истории, файл скачивается MediaStore и
/// расшифровывается как обычное вложение. Здесь он только показывается.
struct StickerBubble: View {
    @EnvironmentObject private var session: AppSession
    let media: NXMedia
    var ref:NXStickerPackRef? = nil
    @State private var data: Data?
    var body: some View {
        Group {
            if let data { NXStickerSurface(bytes:data,size:150) }
            else if let thumb=media.thumbnailImage { Image(uiImage:thumb).resizable().scaledToFit() }
            else { ProgressView() }
        }
        .frame(width:150,height:150)
        .task(id:media.mediaId) {
            var bytes=media.localPath.flatMap { NXStickerRaster.read(URL(fileURLWithPath:$0)) }
            if bytes==nil,let file=try? await MediaStore.shared.file(for:media) { bytes=NXStickerRaster.read(file) }
            guard let bytes else { return }
            data=await session.stickerLibrary?.upgrade(bytes,ref:ref) ?? bytes
        }
    }
}
