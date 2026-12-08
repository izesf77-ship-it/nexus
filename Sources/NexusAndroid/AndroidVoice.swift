//
//  AndroidVoice.swift
//  NexusAndroid
//
//  Голосовые сообщения: запись через MediaRecorder, проигрывание через
//  MediaPlayer. Никакого собственного кодека — AAC в контейнере MP4, тот же
//  m4a, что пишет iOS через AVAudioRecorder, поэтому голосовое с iPhone
//  открывается на Android и наоборот.
//
//  Сами MediaRecorder и MediaPlayer живут в Kotlin (`MediaBridge`): нативный
//  Swift не может импортировать android.media. Здесь остаётся то, что должно
//  быть в Swift, — таймер, волна, состояние экрана.
//

import Foundation
import SwiftUI
import Observation
import NexusCore

@Observable
final class AndroidVoiceRecorder {
    private(set) var isRecording = false
    private(set) var elapsed: Double = 0
    private(set) var level: Double = 0
    private(set) var error: String?

    private var file: URL?
    private var waveform: [Int] = []
    private var ticker: Task<Void, Never>?

    var isAvailable: Bool { true }

    func start() async {
        #if os(Android)
        guard !isRecording else { return }
        let granted = await UIApplication.shared.requestPermission("android.permission.RECORD_AUDIO")
        guard granted else {
            error = "Нужен доступ к микрофону"
            return
        }
        let url = AndroidMediaStore.shared.outboxURL(name: "voice.m4a")
        guard AndroidBridge.startVoice(url.path) else {
            error = "Микрофон занят другим приложением"
            return
        }
        file = url
        waveform = []
        elapsed = 0
        level = 0
        isRecording = true
        ticker = Task { [weak self] in
            while let self, self.isRecording {
                try? await Task.sleep(nanoseconds: 100_000_000)
                self.elapsed += 0.1
                let amplitude = max(0, AndroidBridge.voiceAmplitude())
                // Шкала Android — до 32767; логарифм делает тихую речь
                // видимой, а крик не превращает в сплошной столб.
                let normalized = min(1.0, log10(Double(amplitude) + 1) / 4.0)
                self.level = normalized
                self.waveform.append(Int(normalized * 100))
                if self.elapsed >= Self.maxSeconds {
                    await self.stop()
                }
            }
        }
        #else
        error = "Запись доступна только на устройстве"
        #endif
    }

    /// Останавливает запись и возвращает файл. nil — если писать было нечего.
    func stop() async -> (url: URL, duration: Double, waveform: [Int])? {
        #if os(Android)
        guard isRecording, let file else {
            cancel()
            return nil
        }
        ticker?.cancel()
        ticker = nil
        isRecording = false
        // Слишком короткое нажатие — не ошибка пользователя: файл просто
        // выбрасываем, не доводя до stop().
        guard elapsed >= 0.7 else {
            AndroidBridge.cancelVoice()
            self.file = nil
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        // stop() возвращает false, если кодек не успел отдать первый кадр.
        // Это не повод ронять экран чата: запись выбрасываем.
        guard AndroidBridge.stopVoice() else {
            self.file = nil
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        self.file = nil
        let duration = elapsed
        let bars = Self.compact(waveform)
        return (file, duration, bars)
        #else
        return nil
        #endif
    }

    func cancel() {
        ticker?.cancel()
        ticker = nil
        #if os(Android)
        AndroidBridge.cancelVoice()
        if let file { try? FileManager.default.removeItem(at: file) }
        #endif
        file = nil
        isRecording = false
        elapsed = 0
        level = 0
        waveform = []
    }

    /// Голосовое не обрезается на минуте, в отличие от кружка: iOS пишет
    /// столько, сколько человек говорит. Пять минут — предохранитель от
    /// случайно забытой кнопки, а не продуктовое ограничение.
    private static let maxSeconds: Double = 300

    /// Сорок столбиков — столько же, сколько рисует iOS. Длинную запись
    /// усредняем, короткую добиваем, чтобы волна не прыгала при первом кадре.
    static func compact(_ values: [Int], count: Int = 40) -> [Int] {
        guard !values.isEmpty else { return Array(repeating: 12, count: count) }
        if values.count <= count {
            let padding = Array(repeating: 12, count: count - values.count)
            return padding + values
        }
        var result: [Int] = []
        let step = Double(values.count) / Double(count)
        for index in 0..<count {
            let start = Int(Double(index) * step)
            let end = min(values.count, max(start + 1, Int(Double(index + 1) * step)))
            let slice = values[start..<end]
            result.append(slice.max() ?? 12)
        }
        return result
    }
}

@Observable
final class AndroidVoicePlayer {
    static let shared = AndroidVoicePlayer()

    private(set) var playingId: String?
    private(set) var progress: Double = 0

    private var ticker: Task<Void, Never>?

    func isPlaying(_ id: String) -> Bool { playingId == id }

    func toggle(media: NXMedia, url: URL) {
        if playingId == media.mediaId {
            stop()
            return
        }
        stop()
        #if os(Android)
        guard AndroidBridge.startVoicePlayback(url.path) else { return }
        playingId = media.mediaId
        progress = 0
        ticker = Task { [weak self] in
            while let self, self.playingId == media.mediaId {
                try? await Task.sleep(nanoseconds: 100_000_000)
                let duration = max(AndroidBridge.voiceDuration(), 0.1)
                let position = AndroidBridge.voicePosition()
                self.progress = min(1, position / duration)
                if !AndroidBridge.voiceIsPlaying() {
                    self.stop()
                    break
                }
            }
        }
        #endif
    }

    /// Перемотка по волне. Работает только во время проигрывания: держать
    /// отдельную «паузу с позицией» ради перетаскивания — лишнее состояние,
    /// которое расходится с плеером.
    func seek(fraction: Double) {
        #if os(Android)
        guard playingId != nil else { return }
        let duration = AndroidBridge.voiceDuration()
        guard duration > 0 else { return }
        let target = max(0, min(duration, duration * min(1, max(0, fraction))))
        AndroidBridge.seekVoice(target)
        progress = target / duration
        #endif
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
        #if os(Android)
        AndroidBridge.stopVoicePlayback()
        #endif
        playingId = nil
        progress = 0
    }
}
