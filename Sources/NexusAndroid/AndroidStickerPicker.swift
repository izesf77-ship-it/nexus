//
//  AndroidStickerPicker.swift
//  NexusAndroid
//
//  Самостоятельный пикер стикеров для Android: наборы, встроенные emoji-паки,
//  избранное, недавние, выбор по тапу. В ChatView НЕ встраивается — его
//  подключение ведёт другой агент/lead. Интеграция:
//
//      .sheet(isPresented: $showStickers) {
//          AndroidStickerPicker { data in
//              Task { await session.sendSticker(data: data) }
//          }
//      }
//
//  onPick отдаёт байты файла стикера (PNG встроенного или JPEG
//  пользовательского) и набор, из которого он выбран. Отправка —
//  `Session.sendSticker(data:pack:)`: квадрат 512×512 → NXMF-шифрование →
//  MLS-конверт, тот же путь, что у фото; метаданные набора едут в MLS-payload.
//
//  Сетка собрана из HStack-рядов, а не LazyVGrid: в SkipUI LazyVGrid есть не
//  везде (см. ChatBackground.swift). Контекстных меню нет — избранное и
//  удаление вынесены в явные маленькие кнопки под стикером.
//

import Foundation
import SwiftUI
import NexusCore

/// Картинка стикера из локального файла. Файл маленький (512²), поэтому
/// читаем его напрямую; сетевого кеша у стикеров нет.
struct AndroidStickerImage: View {
    let store: AndroidStickerStore
    let sticker: AndroidSticker
    let size: CGFloat

    @Environment(\.nx) var p
    @State var data: Data?

    var body: some View {
        Group {
            if let image = data.flatMap(NXImageTools.image) {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(p.field)
                    Image(systemName: "face.smiling")
                        .font(.system(size: max(14, size * 0.32)))
                        .foregroundStyle(p.textTertiary.opacity(0.6))
                }
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .task(id: sticker.id) {
            data = store.data(for: sticker)
        }
    }
}

struct AndroidStickerPicker: View {
    let session: Session
    let onPick: (Data, AndroidStickerPack?) -> Void
    /// Синхронизация коллекции с аккаунтом (UserSavedPacks) при открытии.
    let onSync: (() async -> Void)?
    /// Удаление набора из коллекции с серверной частью. false — сервер
    /// отказал, локальная копия остаётся.
    let onDeletePack: ((AndroidStickerPack) async -> Bool)?

    @Environment(\.dismiss) var dismiss
    @Environment(\.nx) var p

    @State var openPackID: String?
    @State var isCreatingPack = false
    @State var newPackTitle = ""
    @State var isRenamingPack = false
    @State var renameTitle = ""
    @State var pendingDeletePackID: String?
    @State var errorMessage: String?

    private var store: AndroidStickerStore { session.stickerStore }

    init(session: Session, initialPackID: String? = nil,
         onSync: (() async -> Void)? = nil,
         onDeletePack: ((AndroidStickerPack) async -> Bool)? = nil,
         onPick: @escaping (Data, AndroidStickerPack?) -> Void) {
        self.session = session
        self.onSync = onSync
        self.onDeletePack = onDeletePack
        self.onPick = onPick
        _openPackID = State(initialValue: initialPackID)
    }

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(p.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
                if let packID = openPackID, let pack = store.pack(withID: packID) {
                    packDetail(pack)
                } else {
                    home
                }
            }
        }
        .task {
            // Локальные наборы видны сразу; серверные подтягиваются следом.
            await onSync?()
        }
    }

    // MARK: Заголовок

    private var headerTitle: String {
        if let id = openPackID, let pack = store.pack(withID: id) { return pack.title }
        return "Стикеры"
    }

    private var header: some View {
        HStack(spacing: 10) {
            if openPackID != nil {
                Button {
                    closePack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.accent)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
            }
            Text(headerTitle)
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(p.text)
                .lineLimit(1)
            Spacer(minLength: 0)
            if openPackID == nil && !isCreatingPack {
                Button {
                    newPackTitle = ""
                    isCreatingPack = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.accent)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
            }
            Button {
                dismiss()
            } label: {
                Text("Закрыть")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    // MARK: Главный экран

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if isCreatingPack {
                    newPackRow
                }
                if !store.recentStickers.isEmpty {
                    strip("Недавние", store.recentStickers)
                }
                if !store.favoriteStickers.isEmpty {
                    strip("Избранное", store.favoriteStickers)
                }
                Text("Наборы")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
                ForEach(store.packs) { pack in
                    packRow(pack)
                }
                Text("Стикеры уходят в чат обычными изображениями через MLS/E2EE. Анимированных стикеров нет.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textTertiary)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
    }

    private var newPackRow: some View {
        HStack(spacing: 8) {
            TextField("Название набора", text: $newPackTitle)
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(p.text)
                .padding(.horizontal, 12)
                .frame(height: 42)
                .background(p.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            Button {
                createPack()
            } label: {
                Text("Создать")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.accentText)
                    .padding(.horizontal, 12)
                    .frame(height: 42)
                    .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(newPackTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button {
                isCreatingPack = false
                newPackTitle = ""
            } label: {
                Text("Отмена")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
            }
            .buttonStyle(.plain)
        }
    }

    private func strip(_ title: String, _ stickers: [AndroidSticker]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(p.textSecondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(stickers) { sticker in
                        Button {
                            pick(sticker)
                        } label: {
                            AndroidStickerImage(store: store, sticker: sticker, size: 58)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 1)
            }
        }
    }

    private func packRow(_ pack: AndroidStickerPack) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    openPackID = pack.id
                    isRenamingPack = false
                    pendingDeletePackID = nil
                } label: {
                    HStack(spacing: 12) {
                        if let cover = pack.cover {
                            AndroidStickerImage(store: store, sticker: cover, size: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(p.field)
                                    .frame(width: 52, height: 52)
                                Image(systemName: "photo.on.rectangle.angled")
                                    .font(.system(size: 18))
                                    .foregroundStyle(p.textTertiary)
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pack.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(p.text)
                                .lineLimit(1)
                            Text(packSummary(pack))
                                .font(.system(size: 11.5))
                                .foregroundStyle(p.textTertiary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(p.textTertiary)
                    }
                }
                .buttonStyle(.plain)
                if !pack.builtIn {
                    Button {
                        pendingDeletePackID = pack.id
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(p.danger)
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
            .background(p.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            if pendingDeletePackID == pack.id {
                deleteConfirmRow(packID: pack.id, title: pack.title)
            }
        }
    }

    private func deleteConfirmRow(packID: String, title: String) -> some View {
        let saved = store.pack(withID: packID)?.isSavedCollectionPack == true
        return HStack(spacing: 10) {
            Text(saved ? "Убрать «\(title)» из коллекции?" : "Удалить «\(title)» со стикерами?")
                .font(.system(size: 12.5))
                .foregroundStyle(p.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button {
                deletePack(packID)
            } label: {
                Text("Удалить")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(p.danger)
            }
            .buttonStyle(.plain)
            Button {
                pendingDeletePackID = nil
            } label: {
                Text("Отмена")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
    }

    // MARK: Экран набора

    private func packDetail(_ pack: AndroidStickerPack) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if pendingDeletePackID == pack.id {
                    deleteConfirmRow(packID: pack.id, title: pack.title)
                }
                if pack.serverAvailable == false {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Набор удалён или недоступен на сервере. Копия на устройстве сохранена.")
                            .font(.system(size: 12))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(p.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(p.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                if pack.isOwnedCustomPack {
                    if isRenamingPack {
                        renameRow(pack)
                    } else {
                        HStack(spacing: 10) {
                            Button {
                                renameTitle = pack.title
                                isRenamingPack = true
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "pencil")
                                        .font(.system(size: 12, weight: .semibold))
                                    Text("Переименовать")
                                        .font(.system(size: 12.5, weight: .semibold))
                                }
                                .foregroundStyle(p.accent)
                            }
                            .buttonStyle(.plain)
                            Spacer(minLength: 0)
                        }
                    }
                    addPhotoButton(pack)
                }
                ForEach(Array(stickerRows(pack.stickers).enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 10) {
                        ForEach(row) { sticker in
                            stickerCell(sticker, pack: pack)
                        }
                        if row.count < 4 {
                            ForEach(0..<(4 - row.count), id: \.self) { _ in
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
                if pack.stickers.isEmpty {
                    Text(pack.isOwnedCustomPack
                         ? "В наборе пока нет стикеров. Добавьте фото — оно обрежется в квадрат 512×512 и останется на устройстве."
                         : "В наборе пока нет стикеров.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(p.textTertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 18)
                        .padding(.top, 6)
                }
                if pack.isOwnedCustomPack || pack.isSavedCollectionPack {
                    Button {
                        pendingDeletePackID = pack.id
                    } label: {
                        Text(pack.isSavedCollectionPack ? "Удалить из коллекции" : "Удалить набор")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(p.danger)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
    }

    private func stickerRows(_ stickers: [AndroidSticker]) -> [[AndroidSticker]] {
        stride(from: 0, to: stickers.count, by: 4).map {
            Array(stickers[$0..<min($0 + 4, stickers.count)])
        }
    }

    private func renameRow(_ pack: AndroidStickerPack) -> some View {
        HStack(spacing: 8) {
            TextField("Название набора", text: $renameTitle)
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(p.text)
                .padding(.horizontal, 10)
                .frame(height: 38)
                .background(p.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            Button {
                if store.renamePack(pack.id, title: renameTitle) {
                    isRenamingPack = false
                } else {
                    errorMessage = "Введите название набора"
                }
            } label: {
                Text("Сохранить")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(p.accentText)
                    .padding(.horizontal, 10)
                    .frame(height: 38)
                    .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            Button {
                isRenamingPack = false
            } label: {
                Text("Отмена")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
            }
            .buttonStyle(.plain)
        }
    }

    private func addPhotoButton(_ pack: AndroidStickerPack) -> some View {
        Button {
            let account = store
            AndroidPhotoPicker.pickFeedImages(maximum: 10, stickers: true) { photos, problem in
                guard account === session.stickerStore else { return }
                if let problem { errorMessage = problem; return }
                for photo in photos.reversed() {
                    if account.add(png: photo, to: pack.id) == nil {
                        errorMessage = "Часть файлов не добавлена. До 100 стикеров и 5 МБ на набор."
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "photo")
                    .font(.system(size: 13, weight: .semibold))
                Text("Добавить до 10 изображений")
                    .font(.system(size: 13.5, weight: .semibold))
            }
            .foregroundStyle(p.accent)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func stickerCell(_ sticker: AndroidSticker, pack: AndroidStickerPack) -> some View {
        VStack(spacing: 4) {
            Button {
                pick(sticker)
            } label: {
                AndroidStickerImage(store: store, sticker: sticker, size: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }
            .buttonStyle(.plain)
            HStack(spacing: 6) {
                Button {
                    store.toggleFavorite(sticker)
                } label: {
                    Image(systemName: store.isFavorite(sticker) ? "star.fill" : "star")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(store.isFavorite(sticker) ? p.accent : p.textTertiary)
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(.plain)
                if pack.isOwnedCustomPack && !sticker.isBuiltIn {
                    Button {
                        store.remove(sticker, fromPack: pack.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(p.textTertiary)
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Действия

    private func pick(_ sticker: AndroidSticker) {
        guard let data = store.data(for: sticker) else {
            errorMessage = "Стикер не читается"
            return
        }
        store.recordUse(sticker)
        let pack = store.pack(containing: sticker)
        onPick(data, pack)
        dismiss()
    }

    private func createPack() {
        guard let pack = store.createPack(title: newPackTitle) else {
            errorMessage = "Введите название набора"
            return
        }
        newPackTitle = ""
        isCreatingPack = false
        openPackID = pack.id
        pendingDeletePackID = nil
        isRenamingPack = false
    }

    private func deletePack(_ id: String) {
        guard let pack = store.pack(withID: id) else { return }
        if openPackID == id { openPackID = nil }
        pendingDeletePackID = nil
        isRenamingPack = false
        if let onDeletePack {
            Task { @MainActor in
                if !(await onDeletePack(pack)) {
                    errorMessage = "Не удалось удалить набор с сервера. Проверьте соединение."
                }
            }
        } else if !pack.builtIn {
            _ = store.deletePack(id)
        }
    }

    private func closePack() {
        openPackID = nil
        isRenamingPack = false
        pendingDeletePackID = nil
    }

    private func packSummary(_ pack: AndroidStickerPack) -> String {
        if pack.builtIn { return "Встроенный · \(pack.stickers.count)" }
        if pack.serverAvailable == false { return "Недоступен на сервере · \(pack.stickers.count)" }
        if pack.isSavedCollectionPack { return "Сохранённый · \(pack.stickers.count)" }
        return "\(pack.stickers.count) стикеров"
    }
}
