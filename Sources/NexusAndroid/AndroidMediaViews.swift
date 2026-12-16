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
    /// Сколько места реально оставила лента: ширина пузыря не может быть
    /// больше неё даже на узком устройстве.
    var availableWidth: CGFloat = 230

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
        let limit = max(1, min(maxWidth, availableWidth))
        let fitted = NXPhotoBubbleLayout.size(pixelWidth: media.width,
                                               pixelHeight: media.height,
                                               availableWidth: limit)
        return (fitted.width, fitted.height)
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
    var availableWidth: CGFloat = 214

    @Environment(\.nx) var p
    @State var loading = false
    @State var failed = false

    private var player: AndroidVoicePlayer { AndroidVoicePlayer.shared }

    private var bars: [Int] {
        let fixed = NXAudioBubbleLayout.playButton + 2 * NXAudioBubbleLayout.spacing
            + NXAudioBubbleLayout.trailingTextWidth
        let raw = Int((max(1, availableWidth) - fixed)
            / (NXAudioBubbleLayout.barWidth + NXAudioBubbleLayout.barSpacing))
        let count = min(NXAudioBubbleLayout.maxBars, max(1, raw))
        let values = media.waveform ?? []
        return values.isEmpty
            ? Array(repeating: NXAudioBubbleLayout.placeholderBar, count: count)
            : NXAudioBubbleLayout.compact(values, count: count)
    }

    private var waveWidth: CGFloat {
        NXAudioBubbleLayout.waveformWidth(barCount: bars.count)
    }

    private var contentWidth: CGFloat {
        let natural = NXAudioBubbleLayout.playButton + 2 * NXAudioBubbleLayout.spacing
            + waveWidth + NXAudioBubbleLayout.trailingTextWidth
        return min(max(1, availableWidth), natural)
    }

    private var tint: Color { mine ? p.bubbleOutText : p.accent }
    private var dim: Color { mine ? p.bubbleOutText.opacity(0.35) : p.textTertiary.opacity(0.45) }

    var body: some View {
        HStack(spacing: NXAudioBubbleLayout.spacing) {
            Button {
                play()
            } label: {
                ZStack {
                    Circle().fill(tint.opacity(0.16))
                    if loading {
                        ProgressView().tint(tint)
                    } else if failed {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(p.danger)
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

            HStack(alignment: .center, spacing: NXAudioBubbleLayout.barSpacing) {
                ForEach(Array(bars.enumerated()), id: \.offset) { index, value in
                    Capsule()
                        .fill(Double(index) / Double(max(bars.count - 1, 1)) <= player.progress
                              ? tint : dim)
                        .frame(width: NXAudioBubbleLayout.barWidth,
                               height: max(3, CGFloat(value) / 100
                                           * NXAudioBubbleLayout.waveformHeight))
                }
            }
            .frame(width: waveWidth, height: NXAudioBubbleLayout.waveformHeight)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onEnded { value in
                        guard player.isPlaying(media.mediaId) else { return }
                        guard waveWidth > 0 else { return }
                        player.seek(fraction: Double(value.location.x / waveWidth))
                    }
            )

            Text(Self.duration(media.duration ?? 0))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(mine ? p.bubbleOutText.opacity(0.75) : p.textTertiary)
                .frame(width: NXAudioBubbleLayout.trailingTextWidth, alignment: .trailing)
        }
        .frame(width: contentWidth, alignment: .leading)
    }

    private func play() {
        // Видеокружок и голосовое не должны звучать одновременно.
        AndroidInlineVideo.hideAll()
        failed = false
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
            guard let url = try? await session.mediaFile(for: media) else {
                failed = true
                return
            }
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
    var availableWidth: CGFloat = 230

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
        if isNote {
            let side = NXVideoNoteBubbleLayout.side(availableWidth: min(170, max(1, availableWidth)))
            return (side, side)
        }
        let fitted = NXPhotoBubbleLayout.size(pixelWidth: media.width,
                                               pixelHeight: media.height,
                                               availableWidth: min(230, max(1, availableWidth)))
        return (fitted.width, fitted.height)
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

// MARK: - Видеокружки inline

/// Видеокружок, который играет прямо в ленте. SwiftUI-пузырь остаётся
/// статичной круглой миниатюрой, а настоящий TextureView+MediaPlayer
/// добавляется поверх него в текущую Activity через `InlineVideoOverlay`.
/// Тап по кружку переключает play/pause, уход с экрана/скролл/клавиатура
/// останавливают и убирают оверлей. Полноэкранная Activity для кружков больше
/// не используется; обычное видео (`NXVideoThumbView`) не затронуто.
struct NXInlineVideoNoteView: View {
    let session: Session
    let media: NXMedia
    let mine: Bool
    var availableWidth: CGFloat = 170

    @Environment(\.nx) var p
    @State var thumb: Data?
    /// Геометрия пузыря в dp. Четыре скаляра вместо CGRect: на Android
    /// Foundation.CGRect и SkipSwiftUI.CGRect — разные типы, и явное имя
    /// типа в состоянии неоднозначно. Frame читаем через GeometryProxy.
    @State var frameX: CGFloat = 0
    @State var frameY: CGFloat = 0
    @State var frameWidth: CGFloat = 0
    @State var frameHeight: CGFloat = 0
    @State var state: NXVideoNoteState = .idle
    @State var loading = false
    @State var failed = false

    private var side: CGFloat {
        NXVideoNoteBubbleLayout.side(availableWidth: availableWidth)
    }

    var body: some View {
        GeometryReader { proxy in
            Button {
                tapped()
            } label: {
                ZStack {
                    if let image = thumb.flatMap(NXImageTools.image) {
                        image.resizable().scaledToFill()
                    } else {
                        LinearGradient(colors: [p.accentSoft, p.field],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }

                    if !state.isActive {
                        Circle()
                            .fill(Color.black.opacity(0.42))
                            .frame(width: 46, height: 46)
                        if loading {
                            ProgressView().tint(.white)
                        } else if failed {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.white)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.leading, 3)
                        }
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
                .frame(width: side, height: side)
                .clipShape(Circle())
                .scaleEffect(NXVideoNoteBubbleLayout.scale(isPlaying: state.isPlaying))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Видеосообщение")
            .onAppear {
                let rect = proxy.frame(in: .global)
                frameX = rect.minX
                frameY = rect.minY
                frameWidth = rect.width
                frameHeight = rect.height
            }
            .onChange(of: proxy.frame(in: .global)) { _, value in
                frameX = value.minX
                frameY = value.minY
                frameWidth = value.width
                frameHeight = value.height
                if state.isActive, value.width > 1 {
                    _ = AndroidInlineVideo.move(id: media.mediaId,
                                                x: Double(value.minX), y: Double(value.minY),
                                                width: Double(side), height: Double(side))
                }
            }
        }
        .frame(width: side, height: side)
        .task(id: media.mediaId) {
            await loadThumbnail()
            while !Task.isCancelled {
                let delay: UInt64 = state.isActive ? 150_000_000 : 1_000_000_000
                try? await Task.sleep(nanoseconds: delay)
                guard state.isActive else { continue }
                let next = AndroidInlineVideo.status(id: media.mediaId)
                if next != state {
                    state = next
                    if next == .error { failed = true }
                }
            }
        }
        .onDisappear {
            _ = AndroidInlineVideo.hide(id: media.mediaId)
        }
    }

    private func loadThumbnail() async {
        if let thumbnail = media.thumbnail {
            thumb = thumbnail
        } else if let cached = AndroidMediaStore.shared.cachedFile(for: media),
                  let bytes = try? Data(contentsOf: cached) {
            thumb = bytes
        }
    }

    private func tapped() {
        if state.isActive {
            _ = AndroidInlineVideo.toggle(id: media.mediaId)
            return
        }
        guard !loading else { return }
        failed = false
        if let cached = AndroidMediaStore.shared.cachedFile(for: media) {
            start(cached)
            return
        }
        loading = true
        Task {
            let url = try? await session.mediaFile(for: media)
            loading = false
            guard let url else {
                failed = true
                return
            }
            start(url)
        }
    }

    private func start(_ url: URL) {
        guard frameWidth > 1, frameHeight > 1 else {
            failed = true
            return
        }
        AndroidVoicePlayer.shared.stop()
        let ok = AndroidInlineVideo.show(id: media.mediaId, path: url.path,
                                         x: Double(frameX), y: Double(frameY),
                                         width: Double(side), height: Double(side),
                                         scale: Double(NXVideoNoteBubbleLayout.playingScale))
        if ok {
            state = .loading
        } else {
            failed = true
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
