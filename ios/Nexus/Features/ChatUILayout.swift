//
//  ChatUILayout.swift
//  NEXUS
//
//  Чистая геометрия элементов чата: ширина пузырей, размеры фото, волна
//  голосового, встроенный видеокружок и порог свайпа «назад». Никаких
//  UIKit/AVFoundation-зависимостей: правила проверяются Stage17ChatUITests.
//
//  Здесь же — источник правды для растяжения пузырей. Раньше внешний
//  `.frame(maxWidth: 320)` предлагал VStack 320 pt, а `Spacer` в строке меты
//  (и в цитате) растягивал его до этой ширины: фото занимало 230 pt слева, а
//  справа оставалось пустое поле. Для сообщения без подписи ширина пузыря
//  теперь фиксируется по содержимому (см. `mediaOnlyBubbleWidth`).
//

import SwiftUI

// MARK: - Ширина ленты

/// Ширина ленты, которую `DialogueView` передаёт внутрь пузырей через
/// окружение. Нужна, чтобы вложение не оказалось шире экрана на узком
/// устройстве или в split view. 393 pt — ширина iPhone 15/16; это запасное
/// значение для превью и тестов.
struct NXChatWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 393
}

extension EnvironmentValues {
    var nxChatWidth: CGFloat {
        get { self[NXChatWidthKey.self] }
        set { self[NXChatWidthKey.self] = newValue }
    }
}

enum NXChatMetrics {
    /// Горизонтальные поля строки сообщения (`MessageRow`).
    static let rowHorizontalPadding: CGFloat = 10
    /// Горизонтальные поля пузыря (`MessageRow`, `.padding(EdgeInsets…)`).
    static let bubbleHorizontalPadding: CGFloat = 10
    /// Минимальный зазор до противоположного края (`Spacer(minLength: 52)`).
    static let oppositeSideGap: CGFloat = 52
    static let fallbackTranscriptWidth: CGFloat = 393
    /// Ниже этого вложение не сжимаем: лучше маленькая картинка, чем
    /// отрицательная ширина в арифметике.
    static let minMediaWidth: CGFloat = 96

    /// Сколько места реально остаётся вложению: ширина ленты минус поля
    /// строки, поля пузыря и зазор до противоположного края. Сверху — ширина
    /// пузыря без полей (`NXMetric.bubbleMaxWidth − 20`).
    static func mediaAvailableWidth(transcriptWidth: CGFloat) -> CGFloat {
        let width = transcriptWidth > 0 ? transcriptWidth : fallbackTranscriptWidth
        let outer = width
            - 2 * rowHorizontalPadding
            - oppositeSideGap
            - 2 * bubbleHorizontalPadding
        let cap = NXMetric.bubbleMaxWidth - 2 * bubbleHorizontalPadding
        return max(minMediaWidth, min(cap, outer))
    }
}

// MARK: - Фото и видео

enum NXPhotoBubbleLayout {
    static let maxWidth: CGFloat = 230
    static let maxHeight: CGFloat = 300
    static let minAspect: CGFloat = 0.55
    static let maxAspect: CGFloat = 1.9
    static let fallbackAspect: CGFloat = 4.0 / 3.0

    /// Пропорция кадра. Экстремальные панорамы и длинные скриншоты
    /// ограничены — как и раньше в `NXMedia.aspectRatio` — чтобы лента не
    /// превращалась в полосу; лишнее срезается `scaledToFill`.
    static func aspect(pixelWidth: Int?, pixelHeight: Int?) -> CGFloat {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else {
            return fallbackAspect
        }
        let ratio = CGFloat(pixelWidth) / CGFloat(pixelHeight)
        return min(maxAspect, max(minAspect, ratio))
    }

    /// Размер кадра в пузыре. Ширина никогда не превышает доступное место и
    /// `maxWidth`; высота — `maxHeight`; пропорция сохраняется.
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

    /// Круг всегда квадратный. На узком экране сторона сжимается вместе с
    /// доступным местом, чтобы не вылезти за ленту.
    static func side(availableWidth: CGFloat) -> CGFloat {
        min(maxSide, max(1, availableWidth))
    }

    /// Небольшое увеличение во время воспроизведения. Масштаб — только
    /// визуальный (`scaleEffect`), поэтому соседние сообщения не сдвигаются.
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
    static let bubbleHorizontalPadding: CGFloat = NXChatMetrics.bubbleHorizontalPadding
    /// Сторона стикера в iOS (`StickerBubble`). Стикеры идут без пузыря, но
    /// ширина нужна для общей таблицы.
    static let stickerSide: CGFloat = 150

    /// Ширина содержимого вложения (без полей пузыря) для данной ширины ленты.
    static func contentWidth(for media: NXMedia, transcriptWidth: CGFloat) -> CGFloat {
        let available = NXChatMetrics.mediaAvailableWidth(transcriptWidth: transcriptWidth)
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

    /// Ширина пузыря для сообщения только с вложением (без подписи и без
    /// системной карточки). Фиксируется по содержимому, чтобы `Spacer` в
    /// строке меты/цитате не растягивал пузырь на всю доступную ширину.
    static func mediaOnlyBubbleWidth(for media: NXMedia, transcriptWidth: CGFloat) -> CGFloat {
        contentWidth(for: media, transcriptWidth: transcriptWidth) + 2 * bubbleHorizontalPadding
    }
}

// MARK: - Свайп от левого края

enum NXEdgeSwipeBack {
    /// Жест начинается только у самого левого края экрана.
    static let edgeWidth: CGFloat = 22
    static let minimumDistance: CGFloat = 12
    static let minDismissDistance: CGFloat = 72
    static let maxDismissDistance: CGFloat = 120
    static let dismissFraction: CGFloat = 0.28
    static let fallbackWidth: CGFloat = 393

    /// Горизонтальный сдвиг экрана, если жест начат у левого края и идёт
    /// вправо. Вертикальные и левые движения возвращают nil и не мешают
    /// ScrollView.
    static func offset(startX: CGFloat, translation: CGSize) -> CGFloat? {
        guard startX >= 0, startX <= edgeWidth else { return nil }
        guard translation.width > 0 else { return nil }
        guard translation.width > abs(translation.height) else { return nil }
        return translation.width
    }

    /// Порог возврата к списку чатов: около 28 % ширины, но не меньше
    /// 72 pt и не больше 120 pt.
    static func threshold(containerWidth: CGFloat) -> CGFloat {
        let width = containerWidth > 0 ? containerWidth : fallbackWidth
        return min(maxDismissDistance, max(minDismissDistance, width * dismissFraction))
    }

    static func shouldDismiss(offset: CGFloat, containerWidth: CGFloat) -> Bool {
        offset >= threshold(containerWidth: containerWidth)
    }
}

// MARK: - Состояние встроенного видеосообщения

/// Чистая машина состояний встроенного видеокружка. Отделена от AVFoundation,
/// чтобы переходы «тап → загрузка → играет → пауза → ошибка» можно было
/// проверить без плеера.
enum NXVideoNotePlayback: String, Equatable {
    case idle
    case loading
    case playing
    case paused
    case failed

    /// Плеер или загрузка активны: пузырь показывает видео, а не превью.
    var isActive: Bool {
        switch self {
        case .loading, .playing, .paused: return true
        case .idle, .failed: return false
        }
    }
}

enum NXVideoNoteTapAction: Equatable {
    case load
    case retry
    case play
    case pause
    case busy
}

extension NXVideoNotePlayback {
    /// Что делает тап по кружку в текущем состоянии.
    func tapAction(isPrepared: Bool) -> NXVideoNoteTapAction {
        switch self {
        case .idle: return .load
        case .loading: return .busy
        case .playing: return .pause
        case .paused: return isPrepared ? .play : .load
        case .failed: return .retry
        }
    }
}
