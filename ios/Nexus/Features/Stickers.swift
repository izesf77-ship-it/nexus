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
    let id: String
    var title: String
    let builtIn: Bool
    var stickers: [Sticker]
    var createdAt: Date

    var cover: Sticker? { stickers.first }
}

// MARK: - Хранилище

/// Хранилище наборов, избранного и недавних стикеров. Наблюдается SwiftUI
/// через @ObservedObject. Методы вызываются с главного потока (UI), тесты
/// создают отдельный экземпляр с временным каталогом.
final class StickerStore: ObservableObject {
    static let shared = StickerStore()

    /// Пользовательские наборы в порядке создания.
    @Published private(set) var customPacks: [StickerPack] = []
    /// id избранных стикеров в порядке добавления в избранное.
    @Published private(set) var favoriteIDs: [String] = []
    /// id недавно использованных стикеров, самые свежие — первыми.
    @Published private(set) var recentIDs: [String] = []

    static let maxRecents = 24
    static let defaultPackID = "custom-mine"
    static let defaultPackTitle = "Мои стикеры"

    /// Все наборы: сначала встроенные, затем пользовательские.
    var packs: [StickerPack] {
        StickerCatalog.builtInPacks.map { pack in
            StickerPack(id: pack.id,
                        title: pack.title,
                        builtIn: true,
                        stickers: pack.recipes.map {
                            Sticker(id: $0.stickerID, addedAt: StickerCatalog.builtInAddedAt)
                        },
                        createdAt: StickerCatalog.builtInAddedAt)
        } + customPacks
    }

    /// Совместимость с прежним API: пользовательские стикеры одним списком.
    var stickers: [Sticker] { customPacks.flatMap(\.stickers) }

    /// Избранные/недавние в виде моделей. Неизвестные id (например, стикер
    /// удалённого набора) молча пропускаются.
    var favoriteStickers: [Sticker] { favoriteIDs.compactMap { sticker(withID: $0) } }
    var recentStickers: [Sticker] { recentIDs.compactMap { sticker(withID: $0) } }

    private let legacyDefaultsKey = "stickers.v1"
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

    func sticker(withID id: String) -> Sticker? {
        if let builtIn = StickerCatalog.builtInSticker(id: id) { return builtIn }
        for pack in customPacks {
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

    /// Удаляет пользовательский набор вместе с файлами его стикеров и
    /// записями в избранном/недавних. Встроенные наборы удалить нельзя.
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

    /// Добавляет фото-стикер в пользовательский набор.
    ///
    /// `packID == nil` — в набор «Мои стикеры» (создаётся при необходимости):
    /// так работает прежний вызов `add(image)`. Встроенный набор нельзя
    /// наполнить фото — nil. Возвращает nil, если картинка не прочиталась или
    /// набор не найден.
    @discardableResult
    func add(_ image: UIImage, to packID: String? = nil) -> Sticker? {
        let targetID = packID ?? Self.defaultPackID
        guard !StickerCatalog.isBuiltIn(targetID) else { return nil }
        let index: Int
        if let existing = customPacks.firstIndex(where: { $0.id == targetID }) {
            index = existing
        } else if targetID == Self.defaultPackID {
            index = ensureDefaultPack()
        } else {
            return nil
        }
        guard let square = MediaImport.square(image),
              let data = square.jpegData(compressionQuality: 0.9) else { return nil }
        let sticker = Sticker(id: UUID().uuidString.lowercased(), addedAt: Date())
        do {
            try data.write(to: directory.appendingPathComponent(sticker.fileName), options: .atomic)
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

    // MARK: Персистентность

    private struct StickerState: Codable {
        var version: Int
        var customPacks: [StickerPack]
        var favoriteIDs: [String]
        var recentIDs: [String]
    }

    private var stateURL: URL { directory.appendingPathComponent(stateFileName) }

    private func ensureDefaultPack() -> Int {
        if let index = customPacks.firstIndex(where: { $0.id == Self.defaultPackID }) {
            return index
        }
        customPacks.append(StickerPack(id: Self.defaultPackID, title: Self.defaultPackTitle,
                                       builtIn: false, stickers: [], createdAt: Date()))
        return customPacks.count - 1
    }

    private func load() {
        if let data = try? Data(contentsOf: stateURL),
           let state = try? JSONDecoder().decode(StickerState.self, from: data) {
            // Пользовательский стикер без файла (переустановка/чистка) не
            // показываем: иначе в сетке будет пустая клетка. Пустой набор
            // оставляем — в него можно добавить фото.
            customPacks = state.customPacks.map { pack in
                StickerPack(id: pack.id,
                            title: pack.title,
                            builtIn: false,
                            stickers: pack.stickers.filter {
                                !$0.isBuiltIn && fm.fileExists(atPath: url(for: $0).path)
                            },
                            createdAt: pack.createdAt)
            }
            let customIDs = Set(customPacks.flatMap { $0.stickers.map(\.id) })
            favoriteIDs = Self.uniqued(state.favoriteIDs.filter {
                StickerCatalog.isBuiltIn($0) || customIDs.contains($0)
            })
            recentIDs = Self.uniqued(state.recentIDs.filter {
                StickerCatalog.isBuiltIn($0) || customIDs.contains($0)
            })
            return
        }
        migrateLegacyStickers()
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
            customPacks = [StickerPack(id: Self.defaultPackID, title: Self.defaultPackTitle,
                                       builtIn: false, stickers: existing, createdAt: Date())]
            persist()
        }
        defaults.removeObject(forKey: legacyDefaultsKey)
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

    @State private var path: [String] = []
    @State private var photoItem: PhotosPickerItem?
    @State private var photoTargetPackID: String?
    @State private var showPhotoPicker = false
    @State private var editorRequest: StickerPackEditorRequest?
    @State private var pendingDeletePackID: String?
    @State private var errorMessage: String?

    private let columns = [GridItem(.adaptive(minimum: 80), spacing: 10)]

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
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            let target = photoTargetPackID
            photoItem = nil
            Task { @MainActor in
                await addPhoto(from: item, to: target)
            }
        }
        .sheet(item: $editorRequest) { request in
            StickerPackEditor(request: request, store: store) { createdID in
                path.append(createdID)
            }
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
            Text("Стикеры этого набора будут удалены с устройства. Уже отправленные в чат сообщения останутся.")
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
                Text(pack.builtIn ? "Встроенный · \(pack.stickers.count)" : "\(pack.stickers.count) стикеров")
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
                    Label("Удалить набор", systemImage: "trash")
                }
            }
        }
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
            guard let data = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data) else {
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
        guard store.deletePack(packID) else { return }
        path.removeAll { $0 == packID }
        Haptics.tap()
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
                LazyVGrid(columns: columns, spacing: 12) {
                    if !pack.builtIn {
                        addTile(pack)
                    }
                    ForEach(pack.stickers) { sticker in
                        cell(sticker)
                    }
                }
                if pack.stickers.isEmpty {
                    Text("В наборе пока нет стикеров. Добавьте фото — оно обрежется в квадрат 512×512 и останется на устройстве.")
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
            if !pack.builtIn {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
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
                        Button(role: .destructive) {
                            onRequestDelete(pack.id)
                        } label: {
                            Label("Удалить набор", systemImage: "trash")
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

    private func cell(_ sticker: Sticker) -> some View {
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
            if !sticker.isBuiltIn {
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
    let media: NXMedia

    @State private var image: UIImage?

    private let side: CGFloat = 150

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else if let thumb = media.thumbnailImage {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFit()
                    .blur(radius: 2)
            } else {
                ProgressView()
            }
        }
        .frame(width: side, height: side)
        .task(id: media.mediaId) {
            if let path = media.localPath, let local = UIImage(contentsOfFile: path) {
                image = local
                return
            }
            if let file = try? await MediaStore.shared.file(for: media),
               let loaded = UIImage(contentsOfFile: file.path) {
                image = loaded
            }
        }
    }
}
