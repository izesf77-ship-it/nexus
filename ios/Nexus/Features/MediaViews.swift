//
//  MediaViews.swift
//  NEXUS
//
//  Пузыри вложений и полноэкранный просмотр. Всё, что показывает открытый
//  файл, сначала спрашивает MediaStore: кэш уже расшифрован на этом
//  устройстве, повторно скачивать и расшифровывать нечего.
//

import Foundation
import SwiftUI
import UIKit
import AVFoundation
import AVKit
import Photos
import QuickLook
import UniformTypeIdentifiers

// MARK: - Форматирование

enum MediaFormat {
    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func bytes(_ value: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: value)
    }

    static func icon(for media: NXMedia) -> String {
        if media.kind == .document || media.kind == .audio {
            switch media.fileExtension {
            case "pdf": return "doc.richtext"
            case "zip", "rar", "7z", "gz": return "archivebox"
            case "doc", "docx": return "doc.text"
            case "xls", "xlsx", "csv": return "tablecells"
            case "ppt", "pptx": return "rectangle.on.rectangle"
            case "txt", "md": return "doc.plaintext"
            case "mp3", "m4a", "wav", "aac", "flac": return "music.note"
            default: return "doc"
            }
        }
        return media.kind.symbol
    }
}

// MARK: - Плеер голосовых

@MainActor
final class NXVoicePlayer: ObservableObject {
    static let shared = NXVoicePlayer()

    @Published private(set) var currentId: String?
    @Published private(set) var isPlaying = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var rate: Float = 1

    private var player: AVAudioPlayer?
    private var timer: Timer?

    func toggle(media: NXMedia, url: URL) {
        // Голосовое и встроенный видеокружок не должны звучать одновременно.
        NXInlineVideoNoteController.pauseActive()
        if currentId == media.mediaId, let player {
            if player.isPlaying {
                player.pause()
                isPlaying = false
                stopTimer()
            } else {
                if player.currentTime >= player.duration - 0.05 {
                    player.currentTime = 0
                    progress = 0
                }
                activateSession()
                player.enableRate = true
                player.rate = rate
                player.play()
                isPlaying = true
                startTimer()
            }
            return
        }
        stop()
        do {
            activateSession()
            let player = try AVAudioPlayer(contentsOf: url)
            player.enableRate = true
            player.rate = rate
            player.prepareToPlay()
            player.play()
            self.player = player
            currentId = media.mediaId
            isPlaying = true
            progress = 0
            startTimer()
        } catch {
            NexusLog.error("voice play: \(error.localizedDescription)")
        }
    }

    func seek(media: NXMedia, to fraction: Double) {
        guard currentId == media.mediaId, let player else { return }
        let value = min(0.99, max(0, fraction))
        player.currentTime = player.duration * value
        progress = value
    }

    func cycleRate() {
        rate = rate == 1 ? 1.5 : (rate == 1.5 ? 2 : 1)
        player?.rate = rate
    }

    func stop() {
        player?.stop()
        player = nil
        stopTimer()
        currentId = nil
        isPlaying = false
        progress = 0
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard let player else { return }
        progress = player.duration > 0 ? min(1, player.currentTime / player.duration) : 0
        if !player.isPlaying {
            isPlaying = false
            stopTimer()
            if progress >= 0.99 {
                progress = 0
                player.currentTime = 0
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)
    }
}

// MARK: - Волна

struct WaveformView: View {
    let bars: [Int]
    let progress: Double
    let tint: Color
    let dim: Color

    /// Ширина столбика и промежуток, при которых волна заполняет отведённую
    /// ширину и не вылезает за неё. При малом числе столбиков ширина
    /// ограничивается, а промежутки растут; при большом — сжимается всё.
    static func metrics(count: Int, width: CGFloat) -> (bar: CGFloat, spacing: CGFloat) {
        let total = max(count, 1)
        let available = max(width, 0.1)
        let maxBar: CGFloat = 3.5
        if total == 1 {
            return (min(maxBar, available), 0)
        }
        var spacing: CGFloat = 2
        var bar = (available - spacing * CGFloat(total - 1)) / CGFloat(total)
        if bar > maxBar {
            bar = maxBar
            spacing = max(1.5, (available - bar * CGFloat(total)) / CGFloat(total - 1))
        }
        if bar < 1 {
            spacing = 0.5
            bar = max(0.5, (available - spacing * CGFloat(total - 1)) / CGFloat(total))
        }
        let used = bar * CGFloat(total) + spacing * CGFloat(total - 1)
        if used > available {
            let scale = available / used
            bar *= scale
            spacing *= scale
        }
        return (bar, spacing)
    }

    var body: some View {
        GeometryReader { geo in
            let count = max(bars.count, 1)
            let metrics = WaveformView.metrics(count: count, width: geo.size.width)
            HStack(alignment: .center, spacing: metrics.spacing) {
                ForEach(Array(bars.enumerated()), id: \.offset) { index, value in
                    Capsule()
                        .fill(Double(index) / Double(max(count - 1, 1)) <= progress ? tint : dim)
                        .frame(width: metrics.bar, height: max(3, CGFloat(value) / 100 * geo.size.height))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Содержимое пузыря

struct MediaContent: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.nxChatWidth) private var chatWidth

    let message: ChatMessage
    let media: NXMedia
    let isOutgoing: Bool
    let onOpen: (MediaViewerItem) -> Void
    let onCancelUpload: () -> Void

    private var availableMediaWidth: CGFloat {
        NXChatMetrics.mediaAvailableWidth(transcriptWidth: chatWidth)
    }

    var body: some View {
        ZStack {
            switch media.kind {
            case .photo, .video:
                visualButton
            case .videoNote:
                inlineVideoNote
            case .voice:
                VoiceBubble(media: media, isOutgoing: isOutgoing)
            case .document, .audio:
                DocumentBubble(media: media, isOutgoing: isOutgoing) {
                    onOpen(.document(media))
                }
            case .sticker:
                StickerBubble(media: media,ref:message.stickerPack)
            }

            if message.status == .sending {
                uploadOverlay
            }
        }
    }

    /// Видеокружок остаётся в ленте: тап запускает или ставит на паузу
    /// встроенный плеер. Пока файл ещё отправляется, тап не перехватываем —
    /// сверху висит оверлей загрузки с кнопкой отмены.
    private var inlineVideoNote: some View {
        InlineVideoNoteBubble(media: media,
                              side: NXVideoNoteBubbleLayout.side(availableWidth: availableMediaWidth))
            .allowsHitTesting(message.status != .sending)
    }

    private var visualButton: some View {
        let size = MediaContent.size(for: media, transcriptWidth: chatWidth)
        return Button {
            onOpen(MediaViewerItem.item(for: media))
        } label: {
            ZStack {
                if let image = media.thumbnailImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    NXColor.cardAlt
                    Image(systemName: media.kind.symbol)
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(NXColor.textSecondary)
                }

                if media.kind == .video {
                    ZStack {
                        Circle().fill(.black.opacity(0.45)).frame(width: 38, height: 38)
                        Image(systemName: "play.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .offset(x: 1)
                    }
                }

                if let duration = media.duration, duration > 0 {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Text(MediaFormat.duration(duration))
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.48), in: Capsule())
                                .padding(7)
                        }
                    }
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(media.kind.title)
    }

    private var uploadOverlay: some View {
        let progress = message.uploadProgress ?? 0
        return ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.black.opacity(0.42))
            VStack(spacing: 7) {
                if media.isUploaded {
                    ProgressView().tint(.white)
                    Text("Отправка…")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white)
                } else {
                    ZStack {
                        Circle()
                            .stroke(.white.opacity(0.22), lineWidth: 3)
                            .frame(width: 42, height: 42)
                        Circle()
                            .trim(from: 0, to: max(0.02, progress))
                            .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .frame(width: 42, height: 42)
                            .rotationEffect(.degrees(-90))
                        Text("\(Int(progress * 100))")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                    Text("Загрузка")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                }
                Button(action: onCancelUpload) {
                    Text("Отмена")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .clipShape(media.kind == .videoNote
                   ? AnyShape(Circle())
                   : AnyShape(RoundedRectangle(cornerRadius: 16, style: .continuous)))
    }

    /// Размер кадра вложения с учётом доступной ширины ленты. Видеокружок
    /// всегда квадратный; фото/видео сохраняют пропорцию в пределах лимитов.
    static func size(for media: NXMedia,
                     transcriptWidth: CGFloat = NXChatMetrics.fallbackTranscriptWidth) -> CGSize {
        let available = NXChatMetrics.mediaAvailableWidth(transcriptWidth: transcriptWidth)
        if media.kind == .videoNote {
            let side = NXVideoNoteBubbleLayout.side(availableWidth: available)
            return CGSize(width: side, height: side)
        }
        return NXPhotoBubbleLayout.size(pixelWidth: media.width,
                                        pixelHeight: media.height,
                                        availableWidth: available)
    }
}

// MARK: - Голосовое

struct VoiceBubble: View {
    @EnvironmentObject private var session: AppSession
    @ObservedObject private var player = NXVoicePlayer.shared
    @Environment(\.nxBubbleStyle) private var bubbleStyle

    let media: NXMedia
    let isOutgoing: Bool

    @State private var loading = false
    @State private var failed = false

    private var active: Bool { player.currentId == media.mediaId }
    private var tint: Color {
        isOutgoing ? bubbleStyle.outgoingText : bubbleStyle.incomingAccent
    }
    /// Незаполненная часть волны: на своём цвете пузыря она выводится из
    /// цвета текста, на теме — прежний приглушённый токен.
    private var dim: Color {
        if isOutgoing { return bubbleStyle.outgoingText.opacity(0.32) }
        guard bubbleStyle.incomingHex != nil else { return NXColor.textTertiary.opacity(0.35) }
        return bubbleStyle.incomingText.opacity(0.28)
    }
    private var durationColor: Color {
        isOutgoing ? bubbleStyle.outgoingMeta : bubbleStyle.incomingMeta
    }
    private var bars: [Int] {
        NXAudioBubbleLayout.displayBars(for: media.waveform)
    }
    private var waveformWidth: CGFloat {
        NXAudioBubbleLayout.waveformWidth(barCount: bars.count)
    }

    var body: some View {
        HStack(spacing: NXAudioBubbleLayout.spacing) {
            Button(action: play) {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.14))
                        .frame(width: NXAudioBubbleLayout.playButton,
                               height: NXAudioBubbleLayout.playButton)
                    if loading {
                        ProgressView().scaleEffect(0.7).tint(tint)
                    } else {
                        Image(systemName: active && player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(tint)
                            .offset(x: active && player.isPlaying ? 0 : 1)
                    }
                }
                .frame(width: NXAudioBubbleLayout.playButton,
                       height: NXAudioBubbleLayout.playButton)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(active && player.isPlaying ? "Пауза" : "Воспроизвести")

            VStack(alignment: .leading, spacing: 3) {
                GeometryReader { geo in
                    WaveformView(bars: bars, progress: active ? player.progress : 0,
                                 tint: tint, dim: dim)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onEnded { value in
                                    guard active else { return }
                                    player.seek(media: media,
                                                to: value.location.x / max(geo.size.width, 1))
                                }
                        )
                }
                .frame(width: waveformWidth, height: NXAudioBubbleLayout.waveformHeight)

                HStack(spacing: 8) {
                    if failed {
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9, weight: .semibold))
                            Text("Не удалось")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(NXColor.danger)
                        .accessibilityLabel("Не удалось загрузить голосовое")
                    } else {
                        Text(MediaFormat.duration(media.duration))
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(durationColor)
                    }
                    if active {
                        Button {
                            player.cycleRate()
                        } label: {
                            Text(rateLabel)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(tint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(tint.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: waveformWidth, alignment: .leading)
            }
        }
    }

    private var rateLabel: String {
        player.rate == 1 ? "1×" : (player.rate == 1.5 ? "1,5×" : "2×")
    }

    private func play() {
        guard !loading else { return }
        failed = false
        if let url = MediaStore.shared.cachedFile(for: media) {
            player.toggle(media: media, url: url)
            return
        }
        loading = true
        Task {
            do {
                let url = try await MediaStore.shared.file(for: media)
                player.toggle(media: media, url: url)
            } catch {
                failed = true
                session.error = error.localizedDescription
            }
            loading = false
        }
    }
}

// MARK: - Документ

struct DocumentBubble: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.nxBubbleStyle) private var bubbleStyle
    @Environment(\.nxChatWidth) private var chatWidth

    let media: NXMedia
    let isOutgoing: Bool
    let onOpen: () -> Void

    @State private var loading = false

    private var accentTint: Color {
        isOutgoing ? bubbleStyle.outgoingText : bubbleStyle.incomingAccent
    }
    private var contentWidth: CGFloat {
        NXDocumentBubbleLayout.width(
            availableWidth: NXChatMetrics.mediaAvailableWidth(transcriptWidth: chatWidth))
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(accentTint.opacity(0.13))
                        .frame(width: 40, height: 40)
                    Image(systemName: MediaFormat.icon(for: media))
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(accentTint)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(media.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(isOutgoing ? bubbleStyle.outgoingText
                                                    : bubbleStyle.incomingText)
                        .lineLimit(1)
                    Text(MediaFormat.bytes(media.size))
                        .font(.system(size: 10.5))
                        .foregroundStyle(isOutgoing ? bubbleStyle.outgoingMeta
                                                    : bubbleStyle.incomingMeta)
                }

                Spacer(minLength: 6)

                if loading {
                    ProgressView().scaleEffect(0.7).tint(accentTint)
                } else {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(isOutgoing ? bubbleStyle.outgoingMeta
                                                    : bubbleStyle.incomingMeta)
                }
            }
            .frame(width: contentWidth, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func open() {
        if MediaStore.shared.cachedFile(for: media) != nil {
            onOpen()
            return
        }
        guard !loading else { return }
        loading = true
        Task {
            do {
                _ = try await MediaStore.shared.file(for: media)
                onOpen()
            } catch {
                session.error = error.localizedDescription
            }
            loading = false
        }
    }
}

// MARK: - Просмотр

enum MediaViewerItem: Identifiable {
    case photo(NXMedia)
    case video(NXMedia)
    case videoNote(NXMedia)
    case document(NXMedia)

    var id: String { media.mediaId }
    var media: NXMedia {
        switch self {
        case .photo(let media), .video(let media), .videoNote(let media), .document(let media):
            return media
        }
    }

    static func item(for media: NXMedia) -> MediaViewerItem {
        switch media.kind {
        case .photo: return .photo(media)
        case .video: return .video(media)
        case .videoNote: return .videoNote(media)
        default: return .document(media)
        }
    }
}

struct MediaViewer: View {
    let item: MediaViewerItem

    @Environment(\.dismiss) private var dismiss
    @State private var fileURL: URL?
    @State private var image: UIImage?
    @State private var loading = true
    @State private var error: String?
    @State private var showShare = false
    @State private var saved = false

    private var media: NXMedia { item.media }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            content
            VStack {
                topBar
                Spacer()
            }
            if loading {
                ProgressView().tint(.white).scaleEffect(1.2)
            }
            if let error {
                Text(error)
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(16)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
                    .padding(30)
            }
        }
        .task {
            // Открытие вложения вытесняет голосовое: два звука одновременно
            // не должны играть, а плеер общий на всё приложение.
            NXVoicePlayer.shared.stop()
            NXInlineVideoNoteController.pauseActive()
            await load()
        }
        .sheet(isPresented: $showShare) {
            if let fileURL {
                ShareSheet(items: [fileURL])
            }
        }
        .alert("Сохранено в Photos", isPresented: $saved) {
            Button("Хорошо", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var content: some View {
        switch item {
        case .photo:
            if let image {
                ZoomableImage(image: image)
            } else if let thumb = media.thumbnailImage {
                Image(uiImage: thumb).resizable().scaledToFit().blur(radius: loading ? 6 : 0)
            }
        case .video:
            if let fileURL {
                VideoPlayerView(url: fileURL)
            }
        case .videoNote:
            if let fileURL {
                LoopingVideoView(url: fileURL)
                    .frame(width: 330, height: 330)
                    .clipShape(Circle())
            }
        case .document:
            if let fileURL {
                QuickLookView(url: fileURL)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.4), in: Circle())
            }
            .accessibilityLabel("Закрыть")

            VStack(alignment: .leading, spacing: 1) {
                Text(media.kind == .document ? media.name : media.kind.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if media.kind == .document || media.kind == .audio {
                    Text("\(MediaFormat.bytes(media.size)) · \(media.mime)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }
            }

            Spacer()

            if item.isVisual {
                Button { save() } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.black.opacity(0.4), in: Circle())
                }
                .accessibilityLabel("Сохранить в Photos")
            }

            if fileURL != nil {
                Button { showShare = true } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.black.opacity(0.4), in: Circle())
                }
                .accessibilityLabel(media.kind == .document ? "Скачать или открыть в другом приложении" : "Поделиться")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let url = try await MediaStore.shared.file(for: media)
            fileURL = url
            if item.isPhoto {
                image = UIImage(contentsOfFile: url.path)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save() {
        Task {
            do {
                switch item {
                case .photo:
                    guard let image else { return }
                    try await MediaSave.photo(image)
                case .video, .videoNote:
                    guard let fileURL else { return }
                    try await MediaSave.video(fileURL)
                case .document:
                    return
                }
                saved = true
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

extension MediaViewerItem {
    var isPhoto: Bool {
        if case .photo = self { return true }
        return false
    }

    var isVisual: Bool {
        switch self {
        case .photo, .video, .videoNote: return true
        case .document: return false
        }
    }
}

// MARK: - Полноэкранные контроллеры

struct ZoomableImage: View {
    let image: UIImage

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .offset(offset)
                .frame(width: geo.size.width, height: geo.size.height)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            scale = min(4, max(1, lastScale * value))
                        }
                        .onEnded { _ in
                            lastScale = scale
                            if scale <= 1 {
                                offset = .zero
                                lastOffset = .zero
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            guard scale > 1 else { return }
                            offset = CGSize(width: lastOffset.width + value.translation.width,
                                            height: lastOffset.height + value.translation.height)
                        }
                        .onEnded { _ in
                            if scale > 1 { lastOffset = offset }
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(NXMotion.smooth) {
                        scale = scale > 1 ? 1 : 2.5
                        lastScale = scale
                        if scale == 1 {
                            offset = .zero
                            lastOffset = .zero
                        }
                    }
                }
        }
    }
}

struct VideoPlayerView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        // Видео в полноэкранном просмотре — контент, а не звонок: звук идёт
        // на громкую, как и у любого плеера.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
        let controller = AVPlayerViewController()
        let player = AVPlayer(url: url)
        controller.player = player
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        player.play()
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        uiViewController.player?.pause()
        uiViewController.player = nil
    }
}

struct LoopingVideoView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PlayerView {
        PlayerView(url: url)
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {}

    static func dismantleUIView(_ uiView: PlayerView, coordinator: ()) {
        uiView.pause()
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        private let player = AVQueuePlayer()
        private var looper: AVPlayerLooper?

        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

        init(url: URL) {
            super.init(frame: .zero)
            let item = AVPlayerItem(url: url)
            looper = AVPlayerLooper(player: player, templateItem: item)
            playerLayer.player = player
            playerLayer.videoGravity = .resizeAspectFill
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio)
            try? session.setActive(true)
            player.play()
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func pause() {
            player.pause()
            playerLayer.player = nil
        }
    }
}

struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

enum MediaSave {
    static func photo(_ image: UIImage) async throws {
        try await requestAccess()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }
    }

    static func video(_ url: URL) async throws {
        try await requestAccess()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }

    private static func requestAccess() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NXMediaError.corrupt("Разрешите доступ к Photos в Настройках")
        }
    }
}

// MARK: - Галерея чата

/// Ссылка, найденная в тексте переписки. Ссылки не приходят вложениями: они
/// живут внутри расшифрованных сообщений, поэтому раздел «Ссылки» собирается
/// из тех же данных, что и лента, — без отдельного запроса к серверу.
struct NXChatLink: Identifiable, Equatable, Sendable {
    let url: URL
    let date: Date

    var id: String { url.absoluteString }

    var display: String {
        if let host = url.host {
            let path = url.path == "/" ? "" : url.path
            return host + path
        }
        return url.absoluteString
    }
}

/// Вынимает ссылки из текстов сообщений. Новые сверху, без повторов: одна и
/// та же ссылка из разных сообщений не должна занимать список дважды.
enum NXChatLinkExtractor {
    static func links(in messages: [ChatMessage]) -> [NXChatLink] {
        // Регулярка создаётся на вызов, а не лежит в static let: NSRegularExpression
        // не Sendable, и общий экземпляр в Swift 6 стал бы гонкой.
        guard let regex = try? NSRegularExpression(
            pattern: #"https?://[^\s<>"']+"#,
            options: [.caseInsensitive]) else { return [] }
        var seen = Set<String>()
        var result: [NXChatLink] = []
        for message in messages.reversed() {
            guard !message.isDeleted, !message.text.isEmpty else { continue }
            let text = message.text
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, options: [], range: range).reversed() {
                guard let matchRange = Range(match.range, in: text) else { continue }
                let raw = String(text[matchRange])
                guard let url = URL(string: raw),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else { continue }
                guard seen.insert(url.absoluteString).inserted else { continue }
                result.append(NXChatLink(url: url, date: message.createdAt))
            }
        }
        return result
    }
}

/// Экран «Медиа и файлы»: всё, чем обменивались в этом чате. Источник — уже
/// загруженные и расшифрованные сообщения; отдельный запрос к серверу не
/// нужен и не делает вид, что галерея знает больше ленты.
struct MediaGalleryView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject private var player = NXVoicePlayer.shared

    let chat: APIChat

    @State private var viewer: MediaViewerItem?
    /// История докачивается страницами: старые фото и видео лежат дальше
    /// первой страницы, которую открыл диалог.
    @State private var loadingHistory = false
    @State private var hasMoreHistory = true
    @State private var historyLoaded = false

    private var messages: [ChatMessage] { session.messages[chat.id] ?? [] }

    private func media(_ kind: NXMediaKind) -> [NXMedia] {
        messages
            .filter { !$0.isDeleted }
            .compactMap(\.media)
            .filter { $0.kind == kind }
    }

    private var photos: [NXMedia] { media(.photo) }
    private var videos: [NXMedia] { media(.video) }
    private var videoNotes: [NXMedia] { media(.videoNote) }
    private var documents: [NXMedia] { media(.document) }
    private var audio: [NXMedia] { media(.audio) }
    private var voice: [NXMedia] { media(.voice) }
    private var links: [NXChatLink] { NXChatLinkExtractor.links(in: messages) }

    private var isEmpty: Bool {
        photos.isEmpty && videos.isEmpty && videoNotes.isEmpty
            && documents.isEmpty && audio.isEmpty && voice.isEmpty && links.isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                if isEmpty && !historyLoaded {
                    VStack(spacing: 12) {
                        ProgressView().tint(NXColor.accent)
                        Text("Загружаем историю вложений…")
                            .font(NXFont.caption)
                            .foregroundStyle(NXColor.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if isEmpty {
                    // Навигация и заголовок остаются на месте: пустой экран —
                    // это состояние раздела, а не повод закрыть его.
                    NXEmptyState(icon: "photo.on.rectangle.angled",
                                 title: "Пока пусто",
                                 message: hasMoreHistory
                                 ? "В загруженной части переписки вложений нет. Можно поискать в более ранней истории."
                                 : "Фотографии, видео, файлы, голосовые и ссылки из этой переписки появятся здесь. Текст и стикеры остаются в чате.",
                                 actionTitle: hasMoreHistory ? "Загрузить более раннее" : nil,
                                 action: emptyStateAction)
                } else {
                    GeometryReader { geo in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 22) {
                                Text("Вложения из этой переписки")
                                    .font(NXFont.caption)
                                    .foregroundStyle(NXColor.textTertiary)
                                    .padding(.horizontal, 4)

                                if !photos.isEmpty {
                                    visualSection(title: "Фото", items: photos, geo: geo)
                                }
                                if !videos.isEmpty {
                                    visualSection(title: "Видео", items: videos, geo: geo)
                                }
                                if !videoNotes.isEmpty {
                                    videoNoteSection(geo: geo)
                                }
                                if !documents.isEmpty {
                                    fileSection(documents)
                                }
                                if !audio.isEmpty {
                                    audioSection(audio)
                                }
                                if !voice.isEmpty {
                                    voiceSection(voice)
                                }
                                if !links.isEmpty {
                                    linkSection(links)
                                }

                                historyFooter
                            }
                            .padding(.horizontal, NXMetric.screenPadding)
                            .padding(.top, 10)
                            .padding(.bottom, 30)
                        }
                        .scrollIndicators(.hidden)
                        .refreshable { await loadHistory() }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(NXColor.bg)
            .navigationTitle("Медиа и файлы")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
        .fullScreenCover(item: $viewer) { item in
            MediaViewer(item: item)
        }
        .task {
            guard !historyLoaded else { return }
            await loadHistory()
        }
    }

    /// Догружает очередную порцию ранней истории. API отдаёт страницы по
    /// before_seq и has_more, поэтому галерея не притворяется, что знает всю
    /// переписку: пока история есть, внизу остаётся честная кнопка.
    private func loadHistory() async {
        guard !loadingHistory else { return }
        loadingHistory = true
        hasMoreHistory = await session.loadMediaHistory(for: chat, maxPages: 8)
        historyLoaded = true
        loadingHistory = false
    }

    private func requestHistoryLoad() {
        guard !loadingHistory else { return }
        Task { await loadHistory() }
    }

    /// Действие пустого состояния: отдельное свойство, чтобы не собирать
    /// optional-замыкание прямо в списке аргументов View.
    private var emptyStateAction: (() -> Void)? {
        guard hasMoreHistory else { return nil }
        return { requestHistoryLoad() }
    }

    @ViewBuilder
    private var historyFooter: some View {
        if loadingHistory || !historyLoaded {
            HStack(spacing: 9) {
                ProgressView().tint(NXColor.accent)
                Text("Загружаем более ранние вложения…")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        } else if hasMoreHistory {
            Button {
                requestHistoryLoad()
            } label: {
                Label("Загрузить более раннее", systemImage: "arrow.down.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(NXColor.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(NXColor.card,
                                in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Сетка

    /// Ширина ячейки адаптируется к экрану, но колонок всегда три — по
    /// требованию компоновки, а не по минимуму adaptive, который на iPhone
    /// рисует четыре колонки.
    private func gridSide(_ geo: GeometryProxy) -> CGFloat {
        let available = geo.size.width - NXMetric.screenPadding * 2
        return max(72, (available - 6) / 3)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            NXSectionHeader(title: title)
            Text("\(count)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(NXColor.textTertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(NXColor.field, in: Capsule())
            Spacer()
        }
    }

    private func visualSection(title: String, items: [NXMedia], geo: GeometryProxy) -> some View {
        let side = gridSide(geo)
        return VStack(alignment: .leading, spacing: 8) {
            sectionHeader(title, count: items.count)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: 3), count: 3),
                      spacing: 3) {
                ForEach(items) { media in
                    Button {
                        viewer = MediaViewerItem.item(for: media)
                    } label: {
                        visualTile(media, side: side)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(media.kind.title)
                }
            }
        }
    }

    private func visualTile(_ media: NXMedia, side: CGFloat) -> some View {
        ZStack {
            NXColor.cardAlt
            if let image = media.thumbnailImage {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: media.kind.symbol)
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(NXColor.textSecondary)
            }

            if media.kind == .video || media.kind == .videoNote {
                ZStack {
                    Circle().fill(.black.opacity(0.42)).frame(width: 30, height: 30)
                    Image(systemName: "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: 1)
                }
            }

            if media.kind == .video, let duration = media.duration, duration > 0 {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(MediaFormat.duration(duration))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.46), in: Capsule())
                    }
                }
                .padding(5)
            }
        }
        .frame(width: side, height: side)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
    }

    /// Кружки видеосообщений — без прямоугольной подложки: они и в чате
    /// круглые, и в галерее не должны превращаться в плитку.
    private func videoNoteSection(geo: GeometryProxy) -> some View {
        let side = gridSide(geo)
        return VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Видеосообщения", count: videoNotes.count)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: 8), count: 3),
                      spacing: 8) {
                ForEach(videoNotes) { media in
                    Button {
                        viewer = .videoNote(media)
                    } label: {
                        ZStack {
                            if let image = media.thumbnailImage {
                                Image(uiImage: image).resizable().scaledToFill()
                            } else {
                                Circle().fill(NXColor.cardAlt)
                                Image(systemName: "video.circle")
                                    .font(.system(size: 22, weight: .light))
                                    .foregroundStyle(NXColor.textSecondary)
                            }
                            Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                            ZStack {
                                Circle().fill(.black.opacity(0.32)).frame(width: 30, height: 30)
                                Image(systemName: "play.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .offset(x: 1)
                            }
                        }
                        .frame(width: side, height: side)
                        .clipShape(Circle())
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Видеосообщение")
                }
            }
        }
    }

    // MARK: Списки

    private func rows<Content: View>(_ items: [NXMedia],
                                     @ViewBuilder row: @escaping (NXMedia) -> Content) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { pair in
                row(pair.element)
                if pair.offset < items.count - 1 {
                    rowDivider
                }
            }
        }
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(NXColor.hairline)
            .frame(height: 0.6)
            .padding(.leading, 64)
    }

    private func fileSection(_ items: [NXMedia]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Файлы", count: items.count)
            rows(items) { media in
                Button {
                    viewer = .document(media)
                } label: {
                    rowContent(icon: MediaFormat.icon(for: media),
                               title: media.name,
                               subtitle: "\(MediaFormat.bytes(media.size)) · \(NXDate.listStamp(date(for: media)))")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func audioSection(_ items: [NXMedia]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Аудио", count: items.count)
            rows(items) { media in
                Button {
                    viewer = .document(media)
                } label: {
                    rowContent(icon: "music.note",
                               title: media.name,
                               subtitle: "\(MediaFormat.bytes(media.size)) · \(NXDate.listStamp(date(for: media)))")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func voiceSection(_ items: [NXMedia]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Голосовые", count: items.count)
            rows(items) { media in
                let active = player.currentId == media.mediaId
                Button {
                    playVoice(media)
                } label: {
                    rowContent(icon: active && player.isPlaying ? "pause.fill" : "waveform",
                               title: "Голосовое сообщение",
                               subtitle: "\(MediaFormat.duration(media.duration)) · \(NXDate.listStamp(date(for: media)))",
                               trailing: active && player.isPlaying ? "pause.circle.fill" : "play.circle")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func linkSection(_ items: [NXChatLink]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Ссылки", count: items.count)
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { pair in
                    Button {
                        openURL(pair.element.url)
                        Haptics.tap()
                    } label: {
                        rowContent(icon: "link",
                                   title: pair.element.display,
                                   subtitle: NXDate.listStamp(pair.element.date),
                                   trailing: "arrow.up.right")
                    }
                    .buttonStyle(.plain)
                    if pair.offset < items.count - 1 {
                        rowDivider
                    }
                }
            }
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func rowContent(icon: String,
                            title: String,
                            subtitle: String,
                            trailing: String = "arrow.down.circle") -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(NXColor.accent)
                .frame(width: 40, height: 40)
                .background(NXColor.accentSoft,
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(NXColor.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Image(systemName: trailing)
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(NXColor.textTertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    /// Дата сообщения, к которому прикреплён файл. nil не бывает: вложение
    /// всегда приходит сообщением, но запасной вариант — сегодня.
    private func date(for media: NXMedia) -> Date {
        messages.last { $0.media?.mediaId == media.mediaId }?.createdAt ?? Date()
    }

    private func playVoice(_ media: NXMedia) {
        if let url = MediaStore.shared.cachedFile(for: media) {
            player.toggle(media: media, url: url)
            return
        }
        Task {
            do {
                let url = try await MediaStore.shared.file(for: media)
                player.toggle(media: media, url: url)
            } catch {
                session.error = error.localizedDescription
            }
        }
    }
}
