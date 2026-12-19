//
//  ChatUILayout.swift
//  NexusAndroid
//
//  Чистая геометрия чата для Android: ширина пузырей, размеры фото, волна
//  голосового, встроенный видеокружок и порог свайпа «назад». Никаких
//  android.*/UIKit-зависимостей — те же правила, что и в iOS-ChatUILayout.
//
//  Внешний контейнер сообщения не должен растягивать пузырь: для сообщения
//  только с вложением ширина фиксируется по содержимому (см.
//  `mediaOnlyBubbleWidth`). Иначе `Spacer` в цитате/строке меты раздвигал
//  пузырь на всю ленту, и фото оказывалось слева от пустого поля.
//

import SwiftUI
import NexusCore

// MARK: - Окружение ленты

/// Глобальный прямоугольник ленты сообщений. Встроенный видеокружок сверяется
/// с ним: если строка ушла за пределы ленты (прокрутка, клавиатура), плеер
/// останавливается и не «плавает» поверх шапки или композера.
struct NXMessageListRectKey: EnvironmentKey {
    static let defaultValue: CGRect = .zero
}

extension EnvironmentValues {
    var nxMessageListRect: CGRect {
        get { self[NXMessageListRectKey.self] }
        set { self[NXMessageListRectKey.self] = newValue }
    }
}

// MARK: - Фото и видео

enum NXPhotoBubbleLayout {
    static let maxWidth: CGFloat = 230
    static let maxHeight: CGFloat = 300
    static let minAspect: CGFloat = 0.55
    static let maxAspect: CGFloat = 1.9
    static let fallbackAspect: CGFloat = 4.0 / 3.0

    static func aspect(pixelWidth: Int?, pixelHeight: Int?) -> CGFloat {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else {
            return fallbackAspect
        }
        let ratio = CGFloat(pixelWidth) / CGFloat(pixelHeight)
        return min(maxAspect, max(minAspect, ratio))
    }

    /// Кадр фото/видео: ширина не больше доступного места и `maxWidth`,
    /// высота не больше `maxHeight`, пропорция сохраняется, лишнее срезает
    /// `scaledToFill`. Никакого «минимального» растягивания, из-за которого
    /// картинка могла не совпасть с контейнером.
    static func size(pixelWidth: Int?, pixelHeight: Int?,
                     availableWidth: CGFloat) -> CGSize {
        let ratio = aspect(pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        let limit = min(maxWidth, max(1, availableWidth))
        let width = min(limit, maxHeight * ratio)
        return CGSize(width: width.rounded(), height: (width / ratio).rounded())
    }
}

// MARK: - Видеокружок

enum NXVideoNoteBubbleLayout {
    static let maxSide: CGFloat = 170
    static let playingScale: CGFloat = 1.08

    static func side(availableWidth: CGFloat) -> CGFloat {
        min(maxSide, max(1, availableWidth))
    }

    static func scale(isPlaying: Bool) -> CGFloat {
        isPlaying ? playingScale : 1
    }
}

// MARK: - Голосовое

enum NXAudioBubbleLayout {
    static let playButton: CGFloat = 36
    static let spacing: CGFloat = 9
    static let waveformHeight: CGFloat = 24
    static let barWidth: CGFloat = 2.5
    static let barSpacing: CGFloat = 2
    static let minWaveformWidth: CGFloat = 96
    static let maxWaveformWidth: CGFloat = 150
    static let maxBars: Int = 28
    static let minBars: Int = 12
    static let defaultBars: Int = 28
    static let placeholderBar: Int = 14

    /// Усредняет длинную волну и добивает короткую, чтобы число столбиков
    /// было предсказуемым. Повторяет логику Android-плеера.
    static func compact(_ values: [Int], count: Int = defaultBars) -> [Int] {
        let target = max(1, count)
        guard !values.isEmpty else {
            return Array(repeating: placeholderBar, count: target)
        }
        if values.count <= target {
            let padding = Array(repeating: placeholderBar, count: target - values.count)
            return padding + values
        }
        var result: [Int] = []
        result.reserveCapacity(target)
        let step = Double(values.count) / Double(target)
        for index in 0..<target {
            let start = Int(Double(index) * step)
            let end = min(values.count, max(start + 1, Int(Double(index + 1) * step)))
            result.append(values[start..<end].max() ?? placeholderBar)
        }
        return result
    }

    /// Столбики для показа: не больше 28 и не меньше 12; пустая волна — ровные
    /// столбики по умолчанию.
    static func displayBars(for waveform: [Int]?) -> [Int] {
        guard let waveform, !waveform.isEmpty else {
            return Array(repeating: placeholderBar, count: defaultBars)
        }
        let count = min(maxBars, max(minBars, waveform.count))
        return compact(waveform, count: count)
    }

    /// Ширина области волны: по числу столбиков, в разумных пределах.
    static func waveformWidth(barCount: Int) -> CGFloat {
        let count = max(1, barCount)
        let natural = CGFloat(count) * barWidth + CGFloat(count - 1) * barSpacing
        return min(maxWaveformWidth, max(minWaveformWidth, natural))
    }

    /// Полная ширина содержимого голосового пузыря (без полей пузыря).
    /// Должна совпадать с тем, что реально раскладывает `VoiceBubble`.
    static func width(for media: NXMedia) -> CGFloat {
        let bars = displayBars(for: media.waveform)
        return playButton + spacing + waveformWidth(barCount: bars.count)
    }
}

// MARK: - Документы

enum NXDocumentBubbleLayout {
    static let preferredWidth: CGFloat = 230

    static func width(availableWidth: CGFloat) -> CGFloat {
        min(preferredWidth, max(1, availableWidth))
    }
}

// MARK: - Пузырь вложения

enum NXChatBubbleLayout {
    static let listHorizontalPadding: CGFloat = 10
    static let bubbleHorizontalPadding: CGFloat = 10
    static let oppositeSideGap: CGFloat = 52
    static let fallbackListWidth: CGFloat = 393
    static let minMediaWidth: CGFloat = 96
    static let stickerSide: CGFloat = 150
    static let maxWidth: CGFloat = 320

    static func mediaAvailableWidth(listWidth: CGFloat) -> CGFloat {
        let width = listWidth > 0 ? listWidth : fallbackListWidth
        let outer = width - 2 * listHorizontalPadding - oppositeSideGap
        return max(minMediaWidth, min(maxWidth, outer) - 2 * bubbleHorizontalPadding)
    }

    static func contentWidth(for media: NXMedia, listWidth: CGFloat) -> CGFloat {
        let available = mediaAvailableWidth(listWidth: listWidth)
        switch media.kind {
        case .photo, .video:
            return NXPhotoBubbleLayout.size(pixelWidth: media.width,
                                            pixelHeight: media.height,
                                            availableWidth: available).width
        case .videoNote:
            return NXVideoNoteBubbleLayout.side(availableWidth: available)
        case .voice:
            return min(available, NXAudioBubbleLayout.width(for: media))
        case .document, .audio:
            return NXDocumentBubbleLayout.width(availableWidth: available)
        case .sticker:
            return min(available, stickerSide)
        }
    }

    /// Ширина пузыря сообщения только с вложением (без подписи и системного
    /// текста): содержимое + поля пузыря. Фиксируется, чтобы гибкие дети
    /// (`Spacer` в цитате, строке меты) не растягивали пузырь на всю ленту.
    static func mediaOnlyBubbleWidth(for media: NXMedia, listWidth: CGFloat) -> CGFloat {
        contentWidth(for: media, listWidth: listWidth) + 2 * bubbleHorizontalPadding
    }
}

// MARK: - Свайп от левого края

enum NXEdgeSwipeBack {
    static let edgeWidth: CGFloat = 22
    static let minimumDistance: CGFloat = 12
    static let minDismissDistance: CGFloat = 72
    static let maxDismissDistance: CGFloat = 120
    static let dismissFraction: CGFloat = 0.28
    static let fallbackWidth: CGFloat = 393

    /// Сдвиг экрана за пальцем: только если жест начат у левого края и идёт
    /// вправо с горизонтальным преобладанием. Иначе nil — лента скроллится,
    /// как обычно.
    static func offset(startX: CGFloat, translation: CGSize) -> CGFloat? {
        guard startX >= 0, startX <= edgeWidth else { return nil }
        guard translation.width > 0 else { return nil }
        guard translation.width > abs(translation.height) else { return nil }
        return translation.width
    }

    static func threshold(containerWidth: CGFloat) -> CGFloat {
        let width = containerWidth > 0 ? containerWidth : fallbackWidth
        return min(maxDismissDistance, max(minDismissDistance, width * dismissFraction))
    }

    static func shouldDismiss(offset: CGFloat, containerWidth: CGFloat) -> Bool {
        offset >= threshold(containerWidth: containerWidth)
    }
}

// MARK: - Состояние встроенного видеосообщения

/// Зеркало состояния Kotlin-оверлея (`InlineVideoOverlay.status`): Swift
/// опрашивает его, пока кружок активен, и решает, что показать/сделать.
enum NXVideoNoteState: String, Equatable {
    case idle
    case loading
    case playing
    case paused
    case error

    init(bridgeStatus: String) {
        switch bridgeStatus {
        case "playing": self = .playing
        case "paused": self = .paused
        case "loading": self = .loading
        case "error": self = .error
        default: self = .idle
        }
    }

    /// Оверлей сейчас на экране (идёт загрузка, играет или стоит на паузе).
    var isActive: Bool {
        self == .loading || self == .playing || self == .paused
    }

    var isPlaying: Bool { self == .playing }
}
