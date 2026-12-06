//
//  Stickers.swift
//  NEXUS
//
//  Свои стикеры из фото. Набор живёт на устройстве: сервер о нём не знает,
//  как и о любом другом локальном удобстве. В чат уезжает обычное изображение
//  с пометкой «стикер», поэтому получатель видит его без пузыря и во весь
//  размер, а не как фото в рамке.
//

import SwiftUI
import UIKit
import PhotosUI

struct Sticker: Identifiable, Codable, Equatable, Hashable {
    let id: String
    let addedAt: Date
    var fileName: String { id + ".jpg" }
}

final class StickerStore: ObservableObject {
    static let shared = StickerStore()

    @Published private(set) var stickers: [Sticker] = []

    private let defaultsKey = "stickers.v1"
    private let directory: URL

    private init() {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                 in: .userDomainMask,
                                                 appropriateFor: nil,
                                                 create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        directory = base.appendingPathComponent("Stickers", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
    }

    func url(for sticker: Sticker) -> URL {
        directory.appendingPathComponent(sticker.fileName)
    }

    /// Возвращает nil, если фото не читается. Дубликаты не схлопываются: две
    /// одинаковые картинки могут быть нужны как два разных стикера.
    @discardableResult
    func add(_ image: UIImage) -> Sticker? {
        guard let square = MediaImport.square(image),
              let data = square.jpegData(compressionQuality: 0.9) else { return nil }
        let sticker = Sticker(id: UUID().uuidString.lowercased(), addedAt: Date())
        do {
            try data.write(to: url(for: sticker), options: .atomic)
        } catch {
            return nil
        }
        stickers.insert(sticker, at: 0)
        persist()
        return sticker
    }

    func remove(_ sticker: Sticker) {
        try? FileManager.default.removeItem(at: url(for: sticker))
        stickers.removeAll { $0.id == sticker.id }
        persist()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let list = try? JSONDecoder().decode([Sticker].self, from: data) else { return }
        // Файл могли потерять при переустановке — такой стикер не показываем,
        // иначе в сетке будет пустая клетка.
        stickers = list.filter { FileManager.default.fileExists(atPath: url(for: $0).path) }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(stickers) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

/// Сетка стикеров в композере. Первая клетка — «добавить из фото», остальные
/// отправляют по тапу; долгое нажатие предлагает удалить.
struct StickerPicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = StickerStore.shared

    let onPick: (Sticker) -> Void

    @State private var photoItem: PhotosPickerItem?
    @State private var showPicker = false
    @State private var error: String?

    private let columns = [GridItem(.adaptive(minimum: 78), spacing: 10)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    addTile
                    ForEach(store.stickers) { sticker in
                        cell(sticker)
                    }
                }
                .padding(14)

                if store.stickers.isEmpty {
                    Text("Свои стикеры из фото. Нажмите «+», выберите снимок — он обрежется в квадрат и останется на этом устройстве.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(NXColor.textTertiary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)
                        .padding(.horizontal, 30)
                        .padding(.top, 4)
                }
            }
            .background(NXColor.bg)
            .navigationTitle("Стикеры")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .photosPicker(isPresented: $showPicker, selection: $photoItem, matching: .images)
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        if store.add(image) == nil {
                            error = "Не удалось сохранить стикер"
                        } else {
                            Haptics.success()
                        }
                    }
                    photoItem = nil
                }
            }
            .alert("NEXUS", isPresented: Binding(get: { error != nil },
                                                 set: { if !$0 { error = nil } })) {
                Button("Хорошо", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
    }

    private var addTile: some View {
        Button {
            showPicker = true
        } label: {
            VStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .medium))
                Text("Из фото")
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(NXColor.accent)
            .frame(width: 78, height: 78)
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
            Haptics.tap()
            onPick(sticker)
            dismiss()
        } label: {
            StickerImage(url: store.url(for: sticker), size: 78)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) {
                store.remove(sticker)
                Haptics.tap()
            } label: {
                Label("Удалить стикер", systemImage: "trash")
            }
        }
    }
}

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
