//
//  AndroidMediaViews.swift
//  NexusAndroid
//
//  Как медиа выглядит в переписке. Фото и стикеры показываются из миниатюры,
//  которая пришла внутри MLS-конверта, — поэтому пузырь рисуется сразу, ещё
//  до скачивания файла. Голосовое играет MediaPlayer, волна приходит в
//  дескрипторе и не пересчитывается на устройстве получателя.
//

import Foundation
import SwiftUI
import NexusCore

// MARK: - Фото и стикеры

struct NXMediaThumbView: View {
    let session: Session
    let media: NXMedia
    let mine: Bool
    var maxWidth: CGFloat = 230
    var maxHeight: CGFloat = 280

    @Environment(\.nx) var p
    @State var data: Data?
    @State var loading = false

    private var isSticker: Bool { media.kind == .sticker }

    var body: some View {
        Group {
            if let image = data.flatMap(NXImageTools.image) {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [p.accentSoft, p.field],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    if loading {
                        ProgressView().tint(p.accent)
                    } else {
                        Image(systemName: media.kind.symbol)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(p.textTertiary)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: isSticker ? 6 : 12, style: .continuous))
        .task(id: media.mediaId) { await load() }
    }

    private var size: (width: CGFloat, height: CGFloat) {
        if isSticker { return (148, 148) }
        let width = CGFloat(media.width ?? 4)
        let height = CGFloat(media.height ?? 3)
        guard width > 0, height > 0 else { return (200, 150) }
        let scale = min(maxWidth / width, maxHeight / height, 1)
        return (max(140, (width * scale).rounded()),
                max(96, (height * scale).rounded()))
    }

    private func load() async {
        if let thumb = media.thumbnail {
            data = thumb
            return
        }
        if let cached = AndroidMediaStore.shared.cachedFile(for: media),
           let bytes = try? Data(contentsOf: cached) {
            data = bytes
            return
        }
        loading = true
        defer { loading = false }
        guard let url = try? await session.mediaFile(for: media),
              let bytes = try? Data(contentsOf: url) else { return }
        data = bytes
    }
}

// MARK: - Голосовое

struct NXVoiceBubbleView: View {
    let session: Session
    let media: NXMedia
    let mine: Bool

    @Environment(\.nx) var p
    @State var loading = false

    private var player: AndroidVoicePlayer { AndroidVoicePlayer.shared }

    private var bars: [Int] {
        let values = media.waveform ?? []
        return AndroidVoiceRecorder.compact(values, count: 28)
    }

    private var tint: Color { mine ? p.bubbleOutText : p.accent }
    private var dim: Color { mine ? p.bubbleOutText.opacity(0.35) : p.textTertiary.opacity(0.45) }

    var body: some View {
        HStack(spacing: 9) {
            Button {
                play()
            } label: {
                ZStack {
                    Circle().fill(tint.opacity(0.16))
                    if loading {
                        ProgressView().tint(tint)
                    } else {
                        Image(systemName: player.isPlaying(media.mediaId) ? "pause.fill" : "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(tint)
                            .padding(.leading, player.isPlaying(media.mediaId) ? 0 : 2)
                    }
                }
                .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)

            HStack(alignment: .center, spacing: 2) {
                ForEach(Array(bars.enumerated()), id: \.offset) { index, value in
                    Capsule()
                        .fill(Double(index) / Double(max(bars.count - 1, 1)) <= player.progress
                              ? tint : dim)
                        .frame(width: 2, height: max(3, CGFloat(value) / 100 * 26))
                }
            }
            .frame(width: 112, height: 26)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onEnded { value in
                        guard player.isPlaying(media.mediaId) else { return }
                        player.seek(fraction: Double(value.location.x / 112))
                    }
            )

            Text(Self.duration(media.duration ?? 0))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(mine ? p.bubbleOutText.opacity(0.75) : p.textTertiary)
        }
        .frame(width: 214, alignment: .leading)
    }

    private func play() {
        if player.isPlaying(media.mediaId) {
            player.stop()
            return
        }
        if let cached = AndroidMediaStore.shared.cachedFile(for: media) {
            player.toggle(media: media, url: cached)
            return
        }
        loading = true
        Task {
            defer { loading = false }
            guard let url = try? await session.mediaFile(for: media) else { return }
            player.toggle(media: media, url: url)
        }
    }

    static func duration(_ value: Double) -> String {
        let total = max(0, Int(value.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Видео и кружки

/// Показ видео и «кружков». Плеер платформенный (TextureView + MediaPlayer),
/// поэтому пузырь остаётся лёгким: миниатюра из конверта, длительность и
/// кнопка запуска. Файл качается только по нажатию.
struct NXVideoThumbView: View {
    let session: Session
    let media: NXMedia
    let mine: Bool

    @Environment(\.nx) var p
    @State var data: Data?
    @State var loading = false

    private var isNote: Bool { media.kind == .videoNote }

    var body: some View {
        Button {
            play()
        } label: {
            ZStack {
                if let image = data.flatMap(NXImageTools.image) {
                    image.resizable().scaledToFill()
                } else {
                    LinearGradient(colors: [p.accentSoft, p.field],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                Circle()
                    .fill(Color.black.opacity(0.42))
                    .frame(width: 46, height: 46)
                if loading {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.leading, 3)
                }
                if let duration = media.duration, duration > 0 {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Text(NXVoiceBubbleView.duration(duration))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.45), in: Capsule())
                        }
                    }
                    .padding(8)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: isNote ? 98 : 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .task(id: media.mediaId) {
            if let thumb = media.thumbnail {
                data = thumb
            }
        }
    }

    private var size: (width: CGFloat, height: CGFloat) {
        if isNote { return (196, 196) }
        let width = CGFloat(media.width ?? 16)
        let height = CGFloat(media.height ?? 9)
        guard width > 0, height > 0 else { return (220, 160) }
        let scale = min(230 / width, 280 / height, 1)
        return (max(160, (width * scale).rounded()),
                max(120, (height * scale).rounded()))
    }

    private func play() {
        if let cached = AndroidMediaStore.shared.cachedFile(for: media) {
            AndroidVideoPlayer.open(url: cached, round: isNote)
            return
        }
        loading = true
        Task {
            defer { loading = false }
            guard let url = try? await session.mediaFile(for: media) else { return }
            AndroidVideoPlayer.open(url: url, round: isNote)
        }
    }
}

// MARK: - Документы

/// Пузырь файла: иконка по расширению, имя и размер. Тап открывает файл в том
/// приложении, которое человек уже поставил, — свой просмотрщик PDF и таблиц
/// здесь был бы хуже системного.
struct NXDocumentBubbleView: View {
    let session: Session
    let media: NXMedia
    let mine: Bool

    @Environment(\.nx) var p
    @State var loading = false
    @State var missing = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill((mine ? Color.white : p.accent).opacity(0.14))
                        .frame(width: 40, height: 40)
                    Image(systemName: NXDocumentFormat.icon(for: media))
                        .font(.system(size: 17))
                        .foregroundStyle(mine ? p.bubbleOutText : p.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(media.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(mine ? p.bubbleOutText : p.text)
                        .lineLimit(1)
                    Text(missing ? "Файл не открылся" : NXDocumentFormat.bytes(media.size))
                        .font(.system(size: 10.5))
                        .foregroundStyle(missing ? p.danger : (mine ? p.bubbleOutText.opacity(0.7) : p.textSecondary))
                }

                Spacer(minLength: 6)

                if loading {
                    ProgressView().scaleEffect(0.7)
                } else {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 17))
                        .foregroundStyle(mine ? p.bubbleOutText.opacity(0.7) : p.textSecondary)
                }
            }
            .frame(width: 230, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Файл \(media.name), \(NXDocumentFormat.bytes(media.size))")
    }

    private func open() {
        guard !loading else { return }
        loading = true
        missing = false
        Task {
            defer { loading = false }
            guard let url = try? await session.mediaFile(for: media) else {
                missing = true
                return
            }
            if !AndroidBridge.openFile(url.path, mime: media.mime) {
                // Нет приложения под этот тип — честно сказать, а не молчать.
                session.error = "Нет приложения, которое открывает \(media.fileExtension.uppercased())"
            }
        }
    }
}

enum NXDocumentFormat {
    static func icon(for media: NXMedia) -> String {
        switch media.fileExtension {
        case "pdf": return "doc.richtext"
        case "zip", "rar", "7z", "gz": return "archivebox"
        case "doc", "docx": return "doc.text"
        case "xls", "xlsx", "csv": return "tablecells"
        case "ppt", "pptx": return "rectangle.on.rectangle"
        case "txt", "md": return "doc.plaintext"
        default: return "doc"
        }
    }

    static func bytes(_ value: Int64) -> String {
        if value < 1024 { return "\(value) Б" }
        let kb = Double(value) / 1024
        if kb < 1024 { return String(format: "%.0f КБ", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f МБ", mb) }
        return String(format: "%.1f ГБ", mb / 1024)
    }
}
