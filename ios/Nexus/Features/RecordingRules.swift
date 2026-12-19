//
//  RecordingRules.swift
//  NEXUS
//
//  Чистые правила записи голосовых и видеокружков: минимальная длительность,
//  проверка файла, жест «удержание / влево — отмена / вверх — фиксация» и
//  сжатие волны. Никакого AVFoundation/UIKit здесь нет: правила одинаково
//  работают в приложении и в тестах, а рекордеры остаются тонкими
//  обёртками над платформенными API.
//

import Foundation
import CoreGraphics

/// Вердикт для только что остановленной записи. Возвращается до создания
/// черновика сообщения, чтобы пустой или слишком короткий файл никогда не
/// попал в outbox и не превратился в пустой пузырь.
enum NXRecordingVerdict: Equatable {
    case ready
    case tooShort
    case emptyFile
}

/// Удаление временного файла записи. Один путь для отмены, ошибок и teardown:
/// отсутствующий файл или nil — не ошибка, повторный вызов безопасен.
enum RecordingFileCleanup {
    @discardableResult
    static func discard(_ url: URL?) -> Bool {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    static func size(of url: URL?) -> Int64 {
        guard let url else { return 0 }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }
}

enum VoiceRecordingRules {
    /// Порог, ниже которого нажатие считается случайным тапом. Chat отправляет
    /// запись только после 0.5 с, но рекордер обязан отбраковать и более
    /// короткий файл: кодек мог успеть создать заголовок без единого кадра.
    static let minimumDuration: TimeInterval = 0.35
    /// После этого порога отпускание пальца отправляет запись, а не оставляет
    /// её в hands-free режиме.
    static let handsFreeThreshold: TimeInterval = 0.5
    /// Предохранитель от забытой кнопки. iOS-композер сам решает, когда
    /// остановить запись, поэтому значение используется только как ориентир
    /// для текста/тестов; Android останавливает запись по этому лимиту.
    static let maximumDuration: TimeInterval = 300
    /// Свайп влево от точки старта, после которого отпускание отменяет запись.
    static let cancelSwipe: CGFloat = 90
    /// Свайп вверх, после которого запись фиксируется (lock).
    static let lockSwipe: CGFloat = 52
    /// Сколько живых уровней хранит рекордер (бары на экране — последние 24).
    static let liveBars = 48
    /// Сколько столбиков уходит в описание сообщения.
    static let waveformBars = 48
    static let minimumBar = 10

    /// Таймер в формате m:ss, с усечением: 0.9 с ещё показываются как 0:00,
    /// ровно как в iOS-часах, чтобы тик не перескакивал через секунду.
    static func format(_ duration: TimeInterval) -> String {
        let total = max(0, Int(duration.rounded(.down)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func validate(duration: TimeInterval, fileSize: Int64) -> NXRecordingVerdict {
        // Сначала длительность: у слишком короткого нажатия файл часто пустой,
        // и сообщение «Слишком коротко» полезнее, чем «не сохранилось».
        if duration < minimumDuration { return .tooShort }
        if fileSize <= 0 { return .emptyFile }
        return .ready
    }

    /// Сжимает накопленные уровни (0…1) в столбики 10…100. Короткая запись
    /// не растягивается: каждый столбик — реальный уровень в своей точке.
    static func compactWaveform(_ samples: [CGFloat],
                                bars: Int = waveformBars) -> [Int] {
        let target = max(1, bars)
        guard !samples.isEmpty else {
            return Array(repeating: minimumBar, count: target)
        }
        return (0..<target).map { index in
            let position = target == 1 ? 0 : Double(index) / Double(target - 1)
            let sampleIndex = min(samples.count - 1,
                                  max(0, Int(position * Double(samples.count - 1))))
            return max(minimumBar, min(100, Int(samples[sampleIndex] * 100)))
        }
    }
}

/// Что сделать с записью, когда палец отпущен.
enum VoiceRecordingGestureOutcome: Equatable {
    case none
    case cancel
    case send
    case keepRecording
}

/// Жест записи: удержание, свайп влево (с armed-состоянием) и свайп вверх.
/// Чистый value-тип без SwiftUI: его можно проверить тестом и подключить в
/// композер на любой платформе. После lock свайп влево больше не отменяет
/// запись — отмена доступна только явной кнопкой.
struct VoiceRecordingGesture: Equatable {
    private(set) var isHolding = false
    private(set) var isLocked = false
    private(set) var cancelArmed = false

    mutating func begin() {
        isHolding = true
        cancelArmed = false
    }

    mutating func update(translation: CGSize) {
        guard isHolding else { return }
        if isLocked {
            cancelArmed = false
            return
        }
        if translation.height <= -VoiceRecordingRules.lockSwipe {
            isLocked = true
            cancelArmed = false
            return
        }
        cancelArmed = translation.width <= -VoiceRecordingRules.cancelSwipe
    }

    /// Отпускание пальца. `.keepRecording` означает «запись продолжается»:
    /// либо сработал lock, либо палец отпущен раньше порога hands-free.
    mutating func release(elapsed: TimeInterval) -> VoiceRecordingGestureOutcome {
        guard isHolding else { return .none }
        isHolding = false
        if cancelArmed {
            reset()
            return .cancel
        }
        if isLocked { return .keepRecording }
        if elapsed >= VoiceRecordingRules.handsFreeThreshold {
            reset()
            return .send
        }
        return .keepRecording
    }

    mutating func reset() {
        isHolding = false
        isLocked = false
        cancelArmed = false
    }
}

enum VideoNoteRecordingRules {
    /// Кружок короче полусекунды — случайный тап по кнопке, а не сообщение.
    static let minimumDuration: TimeInterval = 0.5
    /// Верхняя граница задаётся общим лимитом медиа, чтобы кружок с iPhone и
    /// Android одинаково укладывался в лимит отправки.
    static let maximumDuration: TimeInterval = NXMediaLimits.videoNoteSeconds
    static let cancelSwipe: CGFloat = VoiceRecordingRules.cancelSwipe
    static let lockSwipe: CGFloat = VoiceRecordingRules.lockSwipe

    static func clamp(_ duration: TimeInterval) -> TimeInterval {
        min(maximumDuration, max(0, duration))
    }

    static func format(_ duration: TimeInterval) -> String {
        let total = max(0, Int(clamp(duration).rounded(.down)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func validate(duration: TimeInterval, fileSize: Int64) -> NXRecordingVerdict {
        if duration < minimumDuration { return .tooShort }
        if fileSize <= 0 { return .emptyFile }
        return .ready
    }
}

/// AVFoundation can acknowledge a start after the finger has already lifted.
/// Only the second event may issue stopRecording, and only once per file.
struct VideoNoteStopGate {
    private var started = false
    private var requested = false

    mutating func didStart() -> Bool {
        guard !started else { return false }
        started = true
        return requested
    }

    mutating func requestStop() -> Bool {
        guard !requested else { return false }
        requested = true
        return started
    }
}
