//
//  PhotoViewer.swift
//  NEXUS
//
//  Полноэкранный просмотр фото: чёрный фон, свайп между кадрами, пинч-зум,
//  двойной тап, сброс вниз. Это не «картинка на весь экран», а именно
//  просмотрщик: жест закрытия работает только когда кадр не увеличен, иначе
//  он конфликтует с панорамированием.
//

import SwiftUI
import UIKit

struct PhotoViewerItem: Identifiable, Hashable {
    let id: String
    let url: URL
    let aspect: CGFloat?
}

struct PhotoViewerSource: Identifiable {
    let id = UUID()
    let items: [PhotoViewerItem]
    let start: Int

    /// Собирает только фотографии: видео в ленте открывается своим плеером.
    /// start пересчитывается в индекс среди фото, а не среди всех вложений.
    static func photos(from media: [FeedMedia], start: Int) -> PhotoViewerSource? {
        var items: [PhotoViewerItem] = []
        var startIndex = 0
        for (offset, item) in media.enumerated() {
            guard !item.isVideo, let url = FeedMediaURL.url(item.url) else { continue }
            if offset <= start { startIndex = items.count }
            items.append(PhotoViewerItem(id: item.id,
                                         url: url,
                                         aspect: item.width.flatMap { width in
                                             item.height.map { CGFloat(width) / CGFloat(max($0, 1)) }
                                         }))
        }
        guard !items.isEmpty else { return nil }
        return PhotoViewerSource(items: items, start: min(startIndex, items.count - 1))
    }

    /// Одно фото — аватар или вложение из профиля. nil, если фото нет.
    static func single(_ path: String?, id: String = UUID().uuidString) -> PhotoViewerSource? {
        guard let url = NXMediaURL.resolve(path) else { return nil }
        return PhotoViewerSource(items: [PhotoViewerItem(id: id, url: url, aspect: 1)], start: 0)
    }
}

/// Кеш полноразмерных фото. Отдельный от аватаров: там маленькие кружки,
/// здесь мегабайты, и вытеснять их одним лимитом значит либо мылить аватары,
/// либо держать в памяти десятки снимков.
final class PhotoMemoryCache {
    static let shared = PhotoMemoryCache()

    private let cache = NSCache<NSString, UIImage>()
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 32 << 20, diskCapacity: 128 << 20)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()

    private init() {
        cache.countLimit = 40
    }

    func image(for url: URL) async -> UIImage? {
        if let hit = cache.object(forKey: url.absoluteString as NSString) { return hit }
        guard let (data, _) = try? await session.data(from: url),
              let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: url.absoluteString as NSString)
        return image
    }
}

struct PhotoViewer: View {
    let source: PhotoViewerSource

    @Environment(\.dismiss) private var dismiss
    @State private var index: Int
    @State private var showShare = false
    @State private var notice: String?

    init(source: PhotoViewerSource) {
        self.source = source
        _index = State(initialValue: min(max(source.start, 0), max(source.items.count - 1, 0)))
    }

    private var current: PhotoViewerItem? {
        guard source.items.indices.contains(index) else { return nil }
        return source.items[index]
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            TabView(selection: $index) {
                ForEach(Array(source.items.enumerated()), id: \.element.id) { pair in
                    ZoomableRemotePhoto(item: pair.element) {
                        dismiss()
                    }
                    .tag(pair.offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            topBar
        }
        .statusBarHidden()
        .sheet(isPresented: $showShare) {
            if let current {
                ShareSheet(items: [current.url])
            }
        }
        .alert("NEXUS", isPresented: Binding(get: { notice != nil },
                                              set: { if !$0 { notice = nil } })) {
            Button("Хорошо", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.black.opacity(0.45), in: Circle())
            }
            .accessibilityLabel("Закрыть")

            Spacer()

            if source.items.count > 1 {
                Text("\(index + 1) / \(source.items.count)")
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.45), in: Capsule())
            }

            Spacer()

            Button {
                save()
            } label: {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.black.opacity(0.45), in: Circle())
            }
            .accessibilityLabel("Сохранить в Photos")

            Button {
                showShare = true
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.black.opacity(0.45), in: Circle())
            }
            .accessibilityLabel("Поделиться")
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }

    private func save() {
        guard let current else { return }
        Task {
            guard let image = await PhotoMemoryCache.shared.image(for: current.url) else {
                notice = "Не удалось загрузить фото."
                return
            }
            do {
                try await MediaSave.photo(image)
                Haptics.success()
                notice = "Сохранено в Photos"
            } catch {
                notice = error.localizedDescription
            }
        }
    }
}

/// Один кадр: пинч, двойной тап и панорамирование при увеличении. Пока масштаб
/// равен 1, вертикальный свайп вниз закрывает просмотрщик — привычный жест,
/// который не должен работать на увеличенном кадре.
struct ZoomableRemotePhoto: View {
    let item: PhotoViewerItem
    let onDismiss: () -> Void

    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var drag: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(x: offset.width,
                                y: offset.height + (scale > 1 ? 0 : drag.height))
                        .frame(width: geo.size.width, height: geo.size.height)
                        .gesture(magnification)
                        .simultaneousGesture(dragGesture(in: geo.size))
                        .onTapGesture(count: 2) {
                            toggleZoom()
                        }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(Color.black.opacity(backgroundOpacity))
            .task(id: item.url) {
                image = await PhotoMemoryCache.shared.image(for: item.url)
            }
        }
        .ignoresSafeArea()
    }

    private var backgroundOpacity: Double {
        guard scale <= 1, drag.height > 0 else { return 1 }
        return 1 - min(Double(drag.height) / 700, 0.55)
    }

    private var magnification: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(4, max(1, lastScale * value))
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1 {
                    withAnimation(NXMotion.smooth) {
                        offset = .zero
                        lastOffset = .zero
                    }
                }
            }
    }

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { value in
                if scale > 1 {
                    offset = clamped(CGSize(width: lastOffset.width + value.translation.width,
                                            height: lastOffset.height + value.translation.height),
                                     in: size)
                } else if abs(value.translation.height) > abs(value.translation.width) {
                    drag = value.translation
                }
            }
            .onEnded { value in
                if scale > 1 {
                    lastOffset = offset
                } else {
                    if value.translation.height > 130 {
                        onDismiss()
                    } else {
                        withAnimation(NXMotion.smooth) { drag = .zero }
                    }
                }
            }
    }

    private func clamped(_ value: CGSize, in size: CGSize) -> CGSize {
        let maxX = max(0, size.width * (scale - 1) / 2)
        let maxY = max(0, size.height * (scale - 1) / 2)
        return CGSize(width: min(max(value.width, -maxX), maxX),
                      height: min(max(value.height, -maxY), maxY))
    }

    private func toggleZoom() {
        withAnimation(NXMotion.smooth) {
            if scale > 1 {
                scale = 1
                offset = .zero
                lastOffset = .zero
            } else {
                scale = 2.5
            }
            lastScale = scale
        }
    }
}
