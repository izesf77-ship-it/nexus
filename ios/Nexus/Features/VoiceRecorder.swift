//
//  VoiceRecorder.swift
//  NEXUS
//
//  Запись голосового: удержание, фиксация, отмена, таймер и waveform.
//  Пишем AAC в m4a — маленький файл, который понимают и iOS, и сервер
//  (сервер видит только шифротекст, но формат нужен для длительности).
//
//  Рекордер отвечает только за файл и аудиосессию. Жест (удержание/свайпы)
//  живёт в композере, а чистая логика жеста — в RecordingRules.swift, чтобы
//  её можно было проверить без микрофона и SwiftUI.
//

import Foundation
import AVFoundation
import SwiftUI
import UIKit

@MainActor
final class VoiceRecorder: NSObject, ObservableObject {
    @Published private(set) var isRecording = false
    /// Идёт запрос разрешения/настройка сессии. Нужен, чтобы двойное нажатие
    /// не запускало две записи и чтобы композер мог показать подготовку.
    @Published private(set) var isStarting = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var levels: [CGFloat] = []
    @Published var error: String?

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var fileURL: URL?
    private var allLevels: [CGFloat] = []
    private var interruption: NSObjectProtocol?
    private var background: NSObjectProtocol?
    private var mediaReset: NSObjectProtocol?
    /// Поколение запуска. cancel()/повторный старт увеличивают его, поэтому
    /// запоздавший ответ permission-запроса не начнёт запись после отмены.
    private var generation = 0

    /// Запись уже идёт или вот-вот начнётся (ждём разрешение).
    var isActive: Bool { isRecording || isStarting }
    /// Отправлять имеет смысл только запись, перешагнувшую минимальный порог.
    var canSend: Bool { isRecording && elapsed >= VoiceRecordingRules.minimumDuration }
    var elapsedText: String { VoiceRecordingRules.format(elapsed) }

    func start() async -> Bool {
        if isRecording { return true }
        guard !isStarting else { return false }
        isStarting = true
        generation += 1
        let token = generation
        error = nil
        defer {
            if token == generation { isStarting = false }
        }
        guard await Self.permission() else {
            guard token == generation else { return false }
            error = "Разрешите доступ к микрофону в Настройках"
            return false
        }
        guard token == generation, !isRecording else { return false }
        // Если экран уже ушёл в фон (например, пока висел системный запрос
        // разрешения), не начинаем запись «в кармане».
        guard UIApplication.shared.applicationState != .background else {
            error = "Запись остановлена: приложение ушло в фон"
            return false
        }

        var url: URL?
        do {
            let session = AVAudioSession.sharedInstance()
            // allowBluetooth: гарнитура остаётся рабочим микрофоном, а не
            // только выводом (тот же набор опций, что был проверен раньше).
            try session.setCategory(.playAndRecord, mode: .spokenAudio,
                                    options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)

            let target = MediaOutbox.url(for: "voice.m4a")
            url = target
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000
            ]
            let recorder = try AVAudioRecorder(url: target, settings: settings)
            recorder.isMeteringEnabled = true
            let prepared = recorder.prepareToRecord()
            guard prepared, recorder.record() else {
                recorder.stop()
                RecordingFileCleanup.discard(target)
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                self.error = "Микрофон не начал запись"
                return false
            }
            // Ни одного await между проверкой поколения и стартом нет, но
            // оставляем проверку перед публикацией состояния: так код
            // устойчив к будущим правкам с дополнительными await.
            guard token == generation else {
                recorder.stop()
                RecordingFileCleanup.discard(target)
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                return false
            }
            self.recorder = recorder
            self.fileURL = target
            self.elapsed = 0
            self.levels = []
            self.allLevels = []
            self.isRecording = true
            startTimer()
            observeSession()
            Haptics.tap()
            return true
        } catch {
            if let url { RecordingFileCleanup.discard(url) }
            self.error = "Не удалось начать запись: \(error.localizedDescription)"
            cleanup()
            return false
        }
    }

    /// Останавливает запись и возвращает черновик для outbox. nil — если
    /// запись слишком короткая или файл пустой; такой файл уже удалён.
    func stop() -> NXMediaDraft? {
        guard isRecording, let recorder, let url = fileURL else { return nil }
        // currentTime снимаем до stop(): после остановки AVAudioRecorder
        // сбрасывает счётчик, а длительность нужна для пузыря и лимитов.
        let duration = recorder.currentTime
        recorder.stop()
        stopTimer()
        removeObservers()
        self.recorder = nil
        self.fileURL = nil
        self.isRecording = false
        self.isStarting = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        let size = RecordingFileCleanup.size(of: url)
        switch VoiceRecordingRules.validate(duration: duration, fileSize: size) {
        case .tooShort:
            RecordingFileCleanup.discard(url)
            resetMeters()
            error = "Слишком коротко"
            return nil
        case .emptyFile:
            RecordingFileCleanup.discard(url)
            resetMeters()
            error = "Запись не сохранилась"
            return nil
        case .ready:
            let draft = NXMediaDraft(kind: .voice,
                                     name: "Голосовое сообщение.m4a",
                                     mime: "audio/mp4",
                                     localURL: url,
                                     duration: duration,
                                     waveform: VoiceRecordingRules.compactWaveform(allLevels))
            resetMeters()
            return draft
        }
    }

    func cancel() {
        // Поколение меняется до остановки: если в этот момент ждали ответ
        // permission-запроса, start() после пробуждения увидит чужой token.
        generation += 1
        isStarting = false
        recorder?.stop()
        cleanup()
        isRecording = false
        resetMeters()
    }

    // MARK: - Таймер и уровни

    private func startTimer() {
        stopTimer()
        // .common, а не .default: во время удержания пальца RunLoop может
        // находиться в tracking-режиме, и таймер обязан продолжать тикать.
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard let recorder, recorder.isRecording else { return }
        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0)
        let normalized = min(1, max(0, pow(10, power / 20)))
        // Корень делает тихие места видимыми: иначе waveform — плоская линия.
        let level = CGFloat(sqrt(normalized))
        allLevels.append(level)
        levels.append(level)
        if levels.count > VoiceRecordingRules.liveBars {
            levels.removeFirst(levels.count - VoiceRecordingRules.liveBars)
        }
        elapsed = recorder.currentTime
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func resetMeters() {
        elapsed = 0
        levels = []
        allLevels = []
    }

    private func cleanup() {
        stopTimer()
        removeObservers()
        recorder = nil
        if let fileURL { RecordingFileCleanup.discard(fileURL) }
        fileURL = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Прерывания

    private func observeSession() {
        removeObservers()
        interruption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor in
                    guard let self, self.isRecording else { return }
                    let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                        .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                    if type == .began {
                        self.cancel()
                        self.error = "Запись прервана"
                    }
                }
            }
        background = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isRecording else { return }
                    self.cancel()
                    self.error = "Запись остановлена: приложение ушло в фон"
                }
            }
        mediaReset = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isRecording else { return }
                    self.cancel()
                    self.error = "Запись прервана: аудиосистема перезапущена"
                }
            }
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        if let interruption { center.removeObserver(interruption) }
        if let background { center.removeObserver(background) }
        if let mediaReset { center.removeObserver(mediaReset) }
        interruption = nil
        background = nil
        mediaReset = nil
    }

    private static func permission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    /// Оставлено для совместимости: старые вызовы waveform(from:) продолжают
    /// работать, а логика живёт в VoiceRecordingRules и покрыта тестами.
    nonisolated static func waveform(from samples: [CGFloat], bars: Int = VoiceRecordingRules.waveformBars) -> [Int] {
        VoiceRecordingRules.compactWaveform(samples, bars: bars)
    }
}

struct VoiceRecordingBar: View {
    @ObservedObject var recorder: VoiceRecorder
    let locked: Bool
    let cancelArmed: Bool
    let onCancel: () -> Void
    let onSend: () -> Void
    /// false — если композер держит собственную кнопку отправки (например,
    /// постоянную кнопку микрофона/отправки рядом с полем ввода).
    var showsSend: Bool = true

    private let liveBars = 24

    private var bars: [CGFloat] {
        let tail = Array(recorder.levels.suffix(liveBars))
        return tail.isEmpty
            ? Array(repeating: CGFloat(VoiceRecordingRules.minimumBar) / 100, count: liveBars)
            : tail
    }

    private var waveTint: Color { cancelArmed ? NXColor.danger : NXColor.accent }

    var body: some View {
        VStack(spacing: 6) {
            statusRow
                .accessibilityHidden(true)

            HStack(spacing: 8) {
                Button(role: .destructive, action: onCancel) {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(cancelArmed ? NXColor.accentText : NXColor.danger)
                        .frame(width: 34, height: 34)
                        .background(
                            Circle().fill(cancelArmed ? NXColor.danger : NXColor.danger.opacity(0.12))
                        )
                        .scaleEffect(cancelArmed ? 1.08 : 1)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Отменить запись")

                Circle()
                    .fill(NXColor.danger)
                    .frame(width: 8, height: 8)
                    .opacity(recorder.isRecording ? 1 : 0.3)

                Text(recorder.elapsedText)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(NXColor.text)
                    .frame(width: 42, alignment: .leading)
                    .accessibilityLabel("Длительность записи")
                    .accessibilityValue(recorder.elapsedText)

                HStack(alignment: .center, spacing: 2) {
                    ForEach(Array(bars.enumerated()), id: \.offset) { _, level in
                        Capsule()
                            .fill(waveTint.opacity(0.85))
                            .frame(width: 2.5, height: max(3, level * 26))
                    }
                }
                .frame(height: 26, alignment: .center)
                .frame(maxWidth: .infinity, alignment: .leading)

                if showsSend {
                    Button(action: onSend) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(NXColor.accentText)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(NXColor.accentSolid))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Отправить голосовое")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(NXColor.hairline).frame(height: 0.6)
        }
        .animation(NXMotion.enabled(NXMotion.quick), value: cancelArmed)
        .animation(NXMotion.enabled(NXMotion.quick), value: locked)
    }

    private var statusRow: some View {
        HStack(spacing: 5) {
            if locked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(statusText)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(statusColor)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(Capsule().fill(statusBackground))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusText: String {
        if cancelArmed { return "Отпустите, чтобы отменить" }
        if locked { return "Запись зафиксирована · нажмите ↑, чтобы отправить" }
        return "Вверх — зафиксировать · влево — отмена"
    }

    private var statusColor: Color {
        cancelArmed ? NXColor.danger : (locked ? NXColor.accent : NXColor.textSecondary)
    }

    private var statusBackground: Color {
        cancelArmed ? NXColor.danger.opacity(0.12) : NXColor.card.opacity(0.7)
    }
}
