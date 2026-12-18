//
//  InlineVideoNote.swift
//  NEXUS
//
//  Встроенный видеокружок: играет прямо в пузыре, без отдельного экрана и без
//  модального окна. Превью и круговая маска — те же, что раньше; поверх них
//  появляется AVPlayerLayer, а сам кружок слегка увеличивается, пока идёт
//  воспроизведение. Размер кадра при этом не меняется (масштаб визуальный),
//  поэтому соседние сообщения не прыгают.
//
//  Файл по-прежнему берётся через MediaStore: кэш уже расшифрован на этом
//  устройстве, повторно скачивать и расшифровывать нечего.
//

import SwiftUI
import AVFoundation
import UIKit

// MARK: - Контроллер

@MainActor
final class NXInlineVideoNoteController: ObservableObject {
    @Published private(set) var state: NXVideoNotePlayback = .idle

    /// Текущий плеер. nil до первого успешного `load()` и после `stop()`.
    private(set) var player: AVQueuePlayer?
    @Published private(set) var speed: Float = 1

    func cycleSpeed() {
        speed = speed == 1 ? 1.5 : (speed == 1.5 ? 2 : 1)
        player?.defaultRate = speed
        if state == .playing { player?.rate = speed }
    }

    private let media: NXMedia
    private var looper: AVPlayerLooper?
    private var loadTask: Task<Void, Never>?
    /// Одновременно звучит только один кружок: при старте следующего
    /// предыдущий ставится на паузу.
    private static weak var active: NXInlineVideoNoteController?

    init(media: NXMedia) {
        self.media = media
    }

    var isPlaying: Bool { state == .playing }

    func toggle() {
        switch state.tapAction(isPrepared: player != nil) {
        case .load, .retry:
            load()
        case .busy:
            break
        case .pause:
            pause()
        case .play:
            resume()
        }
    }

    /// Пауза с сохранением позиции. Во время загрузки отменяет её: играть в
    /// фоне, пока экран/приложение неактивны, кружок не должен.
    func pause() {
        switch state {
        case .loading:
            loadTask?.cancel()
            loadTask = nil
            state = .idle
        case .playing:
            player?.pause()
            state = .paused
            if Self.active === self { Self.active = nil }
        case .idle, .paused, .failed:
            break
        }
    }

    /// Полная остановка: экран или строка ушли, плеер освобождается.
    func stop() {
        loadTask?.cancel()
        loadTask = nil
        player?.pause()
        player?.removeAllItems()
        player = nil
        looper = nil
        if Self.active === self { Self.active = nil }
        state = .idle
    }

    /// Останавливает тот кружок, который сейчас реально звучит.
    static func pauseActive() {
        active?.pause()
    }

    // MARK: Загрузка

    private func load() {
        guard state != .loading else { return }
        state = .loading
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let url: URL
                if let cached = MediaStore.shared.cachedFile(for: self.media) {
                    url = cached
                } else {
                    url = try await MediaStore.shared.file(for: self.media)
                }
                guard !Task.isCancelled, self.state == .loading else { return }
                self.activate(url: url)
            } catch {
                guard !Task.isCancelled else { return }
                self.state = .failed
                NexusLog.error("video note inline: \(error.localizedDescription)")
            }
        }
    }

    private func activate(url: URL) {
        // Голосовое и кружок не должны звучать одновременно.
        NXVoicePlayer.shared.stop()
        Self.active?.pause()

        let item = AVPlayerItem(url: url)
        let queue = AVQueuePlayer()
        let looper = AVPlayerLooper(player: queue, templateItem: item)
        self.looper = looper
        self.player = queue

        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)

        state = .playing
        Self.active = self
        queue.defaultRate = speed
        queue.play()
    }

    private func resume() {
        guard let player else {
            state = .idle
            return
        }
        NXVoicePlayer.shared.stop()
        Self.active?.pause()

        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)

        state = .playing
        Self.active = self
        player.play()
    }
}

// MARK: - Слой плеера

private struct NXInlineVideoLayerView: UIViewRepresentable {
    let player: AVQueuePlayer

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.playerLayer.videoGravity = .resizeAspectFill
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }

    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

// MARK: - Кружок в пузыре

struct InlineVideoNoteBubble: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var controller: NXInlineVideoNoteController

    let media: NXMedia
    let side: CGFloat

    init(media: NXMedia, side: CGFloat) {
        self.media = media
        self.side = side
        _controller = StateObject(wrappedValue: NXInlineVideoNoteController(media: media))
    }

    private var isPlaying: Bool { controller.state == .playing }

    var body: some View {
        ZStack {
            if let image = media.thumbnailImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                NXColor.cardAlt
                Image(systemName: "video.fill")
                    .font(.system(size: 28, weight: .regular))
                    .foregroundStyle(NXColor.textSecondary)
            }

            if controller.state.isActive, let player = controller.player {
                NXInlineVideoLayerView(player: player)
                    .frame(width: side, height: side)
            }

            switch controller.state {
            case .loading:
                badge {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.7)
                }
            case .failed:
                VStack(spacing: 3) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Не удалось")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.black.opacity(0.45), in: Capsule())
            case .playing:
                EmptyView()
            case .idle, .paused:
                badge {
                    Image(systemName: "play.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: 1)
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(Circle())
        .overlay { Circle().stroke(.white.opacity(0.16), lineWidth: 1) }
        // Якорь снизу: кружок растёт вверх и не наезжает на поле ввода.
        .scaleEffect(NXVideoNoteBubbleLayout.scale(isPlaying: isPlaying), anchor: .bottom)
        .shadow(color: .black.opacity(isPlaying ? 0.22 : 0),
                radius: isPlaying ? 10 : 0, x: 0, y: isPlaying ? 4 : 0)
        .contentShape(Circle())
        .onTapGesture { controller.toggle() }
        .animation(NXMotion.enabled(NXMotion.smooth), value: isPlaying)
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { controller.pause() }
        }
        .onDisappear { controller.stop() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isPlaying ? "Пауза" : "Воспроизвести видеосообщение")
        .accessibilityAddTraits(.isButton)
        .overlay(alignment: .bottom) {
            if isPlaying {
                Button { controller.cycleSpeed() } label: {
                    Text(controller.speed == 1 ? "1×" : controller.speed == 1.5 ? "1,5×" : "2×")
                        .font(.subheadline.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.black.opacity(0.65), in: Capsule())
                        .frame(minWidth: 48, minHeight: 44)
                }.buttonStyle(.plain).accessibilityLabel("Скорость воспроизведения")
            }
        }
    }

    private func badge<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ZStack {
            Circle().fill(.black.opacity(0.45)).frame(width: 38, height: 38)
            content()
        }
    }
}
