//
//  VoiceRecorder.swift
//  NEXUS
//
//  Запись голосового: удержание, фиксация, отмена, таймер и waveform.
//  Пишем AAC в m4a — маленький файл, который понимают и iOS, и сервер
//  (сервер видит только шифротекст, но формат нужен для длительности).
//

import Foundation
import AVFoundation
import SwiftUI
import UIKit

@MainActor
final class VoiceRecorder: NSObject, ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var levels: [CGFloat] = []
    @Published var error: String?

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var fileURL: URL?
    private var allLevels: [CGFloat] = []
    private var interruption: NSObjectProtocol?
    private var background: NSObjectProtocol?

    func start() async -> Bool {
        guard !isRecording else { return true }
        guard await Self.permission() else {
            error = "Разрешите доступ к микрофону в Настройках"
            return false
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .spokenAudio,
                                    options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)

            let url = MediaOutbox.url(for: "voice.m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000
            ]
            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.isMeteringEnabled = true
            recorder.prepareToRecord()
            guard recorder.record() else {
                throw NXMediaError.corrupt("микрофон не начал запись")
            }
            self.recorder = recorder
            self.fileURL = url
            self.elapsed = 0
            self.levels = []
            self.allLevels = []
            self.isRecording = true
            startTimer()
            observeSession()
            Haptics.tap()
            return true
        } catch {
            self.error = error.localizedDescription
            cleanup()
            return false
        }
    }

    /// Stops and returns a draft ready for the outbox. Returns nil when the
    /// recording was too short to be a message.
    func stop() -> NXMediaDraft? {
        guard let recorder, let fileURL else { return nil }
        let duration = recorder.currentTime
        recorder.stop()
        stopTimer()
        removeObservers()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        isRecording = false
        self.recorder = nil

        guard duration >= 0.35 else {
            try? FileManager.default.removeItem(at: fileURL)
            self.fileURL = nil
            error = "Слишком коротко"
            cleanup()
            return nil
        }
        let attributes = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
        guard (attributes?.fileSize ?? 0) > 0 else {
            try? FileManager.default.removeItem(at: fileURL)
            error = "Запись не сохранилась"
            cleanup()
            return nil
        }
        let draft = NXMediaDraft(kind: .voice,
                                 name: "Голосовое сообщение.m4a",
                                 mime: "audio/mp4",
                                 localURL: fileURL,
                                 duration: duration,
                                 waveform: Self.waveform(from: allLevels))
        self.fileURL = nil
        self.elapsed = 0
        self.levels = []
        self.allLevels = []
        return draft
    }

    func cancel() {
        recorder?.stop()
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        cleanup()
        isRecording = false
        elapsed = 0
        levels = []
        allLevels = []
    }

    // MARK: - Таймер и уровни

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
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
        if levels.count > 48 { levels.removeFirst() }
        elapsed = recorder.currentTime
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func cleanup() {
        stopTimer()
        removeObservers()
        recorder = nil
        if let fileURL, !isRecording { try? FileManager.default.removeItem(at: fileURL) }
        fileURL = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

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
    }

    private func removeObservers() {
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        if let background { NotificationCenter.default.removeObserver(background) }
        interruption = nil
        background = nil
    }

    private static func permission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    static func waveform(from samples: [CGFloat], bars: Int = 48) -> [Int] {
        guard !samples.isEmpty else { return Array(repeating: 10, count: bars) }
        return (0..<bars).map { index in
            let position = bars == 1 ? 0 : Double(index) / Double(bars - 1)
            let sampleIndex = min(samples.count - 1,
                                  max(0, Int(position * Double(samples.count - 1))))
            return max(10, min(100, Int(samples[sampleIndex] * 100)))
        }
    }
}

struct VoiceRecordingBar: View {
    @ObservedObject var recorder: VoiceRecorder
    let locked: Bool
    let cancelArmed: Bool
    let onCancel: () -> Void
    let onSend: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(role: .destructive, action: onCancel) {
                Image(systemName: "trash")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(NXColor.danger)
                    .frame(width: 36, height: 36)
                    .background(NXColor.danger.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Отменить запись")

            Circle()
                .fill(NXColor.danger)
                .frame(width: 8, height: 8)
                .opacity(recorder.isRecording ? 1 : 0.3)

            Text(timeString)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(NXColor.text)
                .frame(width: 44, alignment: .leading)

            HStack(alignment: .center, spacing: 2) {
                ForEach(Array(recorder.levels.suffix(32).enumerated()), id: \.offset) { _, level in
                    Capsule()
                        .fill(NXColor.accent.opacity(0.85))
                        .frame(width: 2.5, height: max(3, level * 26))
                }
                if recorder.levels.isEmpty {
                    Text(locked ? "Запись зафиксирована" : "Говорите…")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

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
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(NXColor.hairline).frame(height: 0.6)
        }
        .overlay(alignment: .top) {
            if !locked {
                Text(cancelArmed ? "Отпустите, чтобы отменить" : "Вверх — зафиксировать · влево — отмена")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(cancelArmed ? NXColor.danger : NXColor.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .offset(y: -26)
                    .transition(.opacity)
            }
        }
    }

    private var timeString: String {
        let total = Int(recorder.elapsed.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
