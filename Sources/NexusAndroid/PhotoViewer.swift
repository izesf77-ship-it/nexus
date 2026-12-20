import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import SwiftUI
import NexusCore

/// Never reuse the previous page's export data while the next file is loading.
struct NXPhotoViewer: View {
    let source: Source
    var onClose: () -> Void
    @State private var index: Int

    enum Source {
        case chat(Session, NXMedia)
        case feed(FeedPhoto)
    }

    init(source: Source, onClose: @escaping () -> Void) {
        self.source = source
        self.onClose = onClose
        if case .feed(let photos) = source {
            _index = State(initialValue: photos.start)
        } else {
            _index = State(initialValue: 0)
        }
    }

    var body: some View {
        NXPhotoPage(source: source, index: index, move: { index = $0 }, close: onClose)
            .id(index)
            .preferredColorScheme(.dark)
            .onAppear {
                AndroidInlineVideo.hideAll()
                AndroidVoicePlayer.shared.stop()
            }
    }
}

struct NXPhotoPage: View {
    let source: NXPhotoViewer.Source
    let index: Int
    let move: (Int) -> Void
    let close: () -> Void
    @State private var original: Data?
    @State private var image: Image?
    @State private var failed = false
    @State private var attempt = 0
    @State private var exporting = false
    @State private var notice = ""

    private var count: Int {
        if case .feed(let photos) = source { return photos.urls.count }
        return 1
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                NXZoomablePhoto(image: image, dismiss: close, turn: turn)
            }
            if failed {
                Button("Фото не загрузилось. Повторить") { attempt += 1 }
                    .padding(14).background(Color.black.opacity(0.7), in: Capsule())
            } else if original == nil {
                ProgressView().tint(Color.white)
            }
            VStack {
                controls
                Spacer()
                if !notice.isEmpty {
                    Text(notice).font(.subheadline).padding(10)
                        .background(Color.black.opacity(0.7), in: Capsule()).padding(.bottom, 18)
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.white)
        .task(id: attempt) { await load() }
    }

    private func turn(_ direction: Int) {
        let target = index + direction
        if target >= 0 && target < count { move(target) }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            control("xmark", "Закрыть", close)
            Spacer()
            if count > 1 {
                control("chevron.left", "Предыдущее фото") { turn(-1) }.disabled(index == 0)
                Text(String(index + 1) + " / " + String(count)).font(.system(size: 13, weight: .semibold))
                control("chevron.right", "Следующее фото") { turn(1) }.disabled(index == count - 1)
            }
            Spacer()
            if exporting {
                ProgressView().tint(Color.white)
            } else if original != nil {
                control("arrow.down.circle", "Сохранить фото") { export(save: true) }
                control("square.and.arrow.up", "Поделиться") { export(save: false) }
            }
        }.padding(.horizontal, 14).padding(.top, 6)
    }

    private func control(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold))
                .frame(width: 40, height: 40).background(Color.black.opacity(0.45), in: Circle())
        }.accessibilityLabel(Text(label))
    }

    private func load() async {
        failed = false
        do {
            let bytes: Data
            switch source {
            case .chat(let session, let media):
                image = media.thumbnail.flatMap(NXImageTools.image)
                let file = try await session.mediaFile(for: media)
                bytes = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: file) }.value
            case .feed(let photo):
                let url = photo.urls[index]
                let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url))
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.mimeType?.hasPrefix("image/") == true else { throw URLError(.badServerResponse) }
                bytes = data
            }
            try Task.checkCancellation()
            guard let full = NXImageTools.image(from: bytes) else { throw URLError(.cannotDecodeContentData) }
            image = full
            original = bytes
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    private func export(save: Bool) {
        guard let bytes = original, !exporting else { return }
        exporting = true
        notice = ""
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> String in
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: temp) }
                do { try bytes.write(to: temp) } catch { return "failed" }
                return AndroidBridge.exportPhoto(temp.path, save: save)
            }.value
            exporting = false
            if result == "saved" { notice = "Фото сохранено в галерею" }
            else if result != "started" { notice = save ? "Не удалось сохранить фото" : "Не удалось поделиться фото" }
        }
    }
}
