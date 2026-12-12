//
//  ThemeSupport.swift
//  Nexus
//
//  Мелочи формата темы, которые нужны общему слою: цветовая математика,
//  ошибки валидации и список фонов чата. Здесь нет ни одного типа SwiftUI —
//  ровно поэтому файл может собираться и под Android, где тема ещё не
//  подключена, но общий `AppearancePayload` уже ссылается на `NXTheme`.
//

import Foundation

enum NXColorMath {
    static func components(_ hex: UInt32) -> (Double, Double, Double) {
        (Double((hex >> 16) & 0xFF) / 255,
         Double((hex >> 8) & 0xFF) / 255,
         Double(hex & 0xFF) / 255)
    }

    static func hex(_ red: Double, _ green: Double, _ blue: Double) -> UInt32 {
        let r = UInt32(max(0, min(1, red)) * 255 + 0.5)
        let g = UInt32(max(0, min(1, green)) * 255 + 0.5)
        let b = UInt32(max(0, min(1, blue)) * 255 + 0.5)
        return (r << 16) | (g << 8) | b
    }

    /// t = 0 возвращает a, t = 1 возвращает b.
    static func mix(_ a: UInt32, _ b: UInt32, _ t: Double) -> UInt32 {
        let (ar, ag, ab) = components(a)
        let (br, bg, bb) = components(b)
        let k = max(0, min(1, t))
        return hex(ar + (br - ar) * k,
                   ag + (bg - ag) * k,
                   ab + (bb - ab) * k)
    }

    /// Относительная яркость по sRGB. Линеаризация обязательна: без неё
    /// светло-индиговый акцент выглядит «тёмным» и получает белый текст,
    /// который на нём не читается.
    static func luminance(_ hex: UInt32) -> Double {
        let (r, g, b) = components(hex)
        func linear(_ channel: Double) -> Double {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// Тёмный или светлый текст поверх заливки: контраст важнее красоты.
    static func readableText(on hex: UInt32) -> UInt32 {
        luminance(hex) > 0.42 ? 0x0C0E13 : 0xFFFFFF
    }

    /// Коэффициент контраста двух цветов по WCAG 2.1: (L1 + 0.05) / (L2 + 0.05).
    /// 1 — цвета совпали, 21 — чёрный на белом. Порог AA для обычного текста
    /// — 4.5, для крупного — 3.0.
    static func contrastRatio(_ a: UInt32, _ b: UInt32) -> Double {
        let first = luminance(a)
        let second = luminance(b)
        let high = max(first, second)
        let low = min(first, second)
        return (high + 0.05) / (low + 0.05)
    }

    /// Текст поверх пользовательского цвета: выбирается вариант с большим
    /// контрастом, без «дизайнерского» порога темы. Порог readableText
    /// подобран под фирменные цвета, но произвольный цвет из системного
    /// ColorPicker может оказаться ровно в зоне, где он ошибается.
    static func readableTextStrict(on hex: UInt32) -> UInt32 {
        let dark: UInt32 = 0x0C0E13
        let white: UInt32 = 0xFFFFFF
        return contrastRatio(hex, white) >= contrastRatio(hex, dark) ? white : dark
    }
}

enum NXThemeError: LocalizedError {
    case unreadable
    case tooLarge
    case wrongFormat
    case unsupportedVersion
    case invalidField(String)

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "Файл не похож на тему NEXUS: не удалось прочитать JSON."
        case .tooLarge:
            return "Файл темы слишком большой. Допустимый размер — до 64 КБ."
        case .wrongFormat:
            return "Это не тема NEXUS: отсутствует маркер формата."
        case .unsupportedVersion:
            return "Тема сделана в новой версии формата. Обновите приложение."
        case .invalidField(let field):
            return "Некорректное поле темы: \(field)."
        }
    }
}

enum NXPattern: String, Codable {
    case none, waves, grid, dots, lines, contours
}

struct NXChatBackgroundPreset: Identifiable, Hashable {
    let id: String
    let title: String
    let light: [UInt32]
    let dark: [UInt32]
    let pattern: NXPattern
    let isDark: Bool

    static let all: [NXChatBackgroundPreset] = [
        .init(id: "nexus", title: "NEXUS", light: [0xF3F4FB, 0xE8EBFA, 0xF7F1FB],
              dark: [0x0B0E14, 0x121724, 0x0D1018], pattern: .contours, isDark: false),
        .init(id: "rose", title: "Роза", light: [0xFDF1F4, 0xFBE4EC, 0xF7EDF7],
              dark: [0x170E12, 0x1F1119, 0x150D11], pattern: .none, isDark: false),
        .init(id: "sky", title: "Небо", light: [0xEEF6FF, 0xE3F0FF, 0xF0F8FF],
              dark: [0x0A1118, 0x0D1822, 0x0A1016], pattern: .none, isDark: false),
        .init(id: "lavender", title: "Лаванда", light: [0xF4F1FE, 0xEBE5FD, 0xF7F2FF],
              dark: [0x110E19, 0x171224, 0x0F0C16], pattern: .none, isDark: false),
        .init(id: "sunset", title: "Закат", light: [0xFFF3EC, 0xFDE8E0, 0xFBEFF3],
              dark: [0x180F0C, 0x22130F, 0x160D0B], pattern: .none, isDark: false),
        .init(id: "mint", title: "Мята", light: [0xEFFAF4, 0xE2F5EC, 0xF0FBF7],
              dark: [0x091310, 0x0C1A15, 0x08110E], pattern: .none, isDark: false),
        .init(id: "waves", title: "Волны", light: [0xEFF3FB, 0xE4EBF9, 0xF3F6FC],
              dark: [0x0A0E16, 0x0E1522, 0x090C13], pattern: .waves, isDark: false),
        .init(id: "grid", title: "Сетка", light: [0xF4F5F9, 0xEBEDF5, 0xF6F7FB],
              dark: [0x0B0D12, 0x10131B, 0x0A0C11], pattern: .grid, isDark: false),
        .init(id: "snow", title: "Снег", light: [0xF6F8FC, 0xEDF2FA, 0xF8FAFD],
              dark: [0x0B0F16, 0x101722, 0x090D13], pattern: .dots, isDark: false),
        .init(id: "lines", title: "Линии", light: [0xF2F4FA, 0xE9EDF7, 0xF5F7FC],
              dark: [0x0A0C12, 0x0F131C, 0x080A0F], pattern: .lines, isDark: false),
        .init(id: "granite", title: "Гранит", light: [0xE9EBF1, 0xDFE3EC, 0xEEF0F5],
              dark: [0x0C0E13, 0x14171F, 0x090B10], pattern: .contours, isDark: true),
        .init(id: "midnight", title: "Полночь", light: [0xE8ECF6, 0xDCE3F2, 0xEDF1F9],
              dark: [0x070A12, 0x0C1220, 0x060810], pattern: .waves, isDark: true)
    ]

    static func preset(id: String) -> NXChatBackgroundPreset? {
        all.first { $0.id == id }
    }
}
