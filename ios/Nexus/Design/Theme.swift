//
//  Theme.swift
//  NEXUS
//
//  Оформление как данные, а не как набор цветов в коде. Тема — это
//  декларативный пакет: две палитры (светлая и тёмная), форма пузырей,
//  типографика и обои. Никакого исполняемого кода внутри пакета нет,
//  поэтому импортированная тема не может получить доступ к файлам, сети
//  или ключам.
//

import SwiftUI
import UIKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Цветовая математика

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
}

// MARK: - Категории

enum NXThemeCategory: String, Codable, CaseIterable, Identifiable {
    case minimal, light, dark, amoled, gradient, glass, premium

    var id: String { rawValue }

    var title: String {
        switch self {
        case .minimal: return "Минимализм"
        case .light: return "Светлые"
        case .dark: return "Тёмные"
        case .amoled: return "AMOLED"
        case .gradient: return "Градиенты"
        case .glass: return "Стекло"
        case .premium: return "Премиум"
        }
    }
}

// MARK: - Палитра темы

struct NXThemeTone: Codable, Hashable {
    var background: UInt32
    var surface: UInt32
    var accent: UInt32
    var bubbleIn: UInt32
    var bubbleOut: UInt32
    var bubbleOutEnd: UInt32
    var text: UInt32
}

struct NXThemeBubble: Codable, Hashable {
    var radius: Double = 20
    var gradient: Bool = true
    var glass: Bool = false
    var opacity: Double = 1
}

enum NXThemeTypeface: String, Codable, CaseIterable, Identifiable {
    case system, rounded, serif

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "Системный"
        case .rounded: return "Округлый"
        case .serif: return "Антиква"
        }
    }

    var design: Font.Design {
        switch self {
        case .system: return .default
        case .rounded: return .rounded
        case .serif: return .serif
        }
    }
}

// MARK: - Тема

struct NXTheme: Codable, Identifiable, Hashable {
    /// Маркер формата. Файл без него не считается темой NEXUS.
    static let format = "nexus.theme"
    static let currentVersion = 1

    var format: String
    var version: Int
    var id: String
    var name: String
    var author: String
    var summary: String
    var category: NXThemeCategory
    var light: NXThemeTone
    var dark: NXThemeTone
    var bubble: NXThemeBubble
    var typeface: NXThemeTypeface
    var wallpaper: String

    init(format: String = NXTheme.format,
         version: Int = NXTheme.currentVersion,
         id: String,
         name: String,
         author: String = "NEXUS",
         summary: String = "",
         category: NXThemeCategory = .minimal,
         light: NXThemeTone,
         dark: NXThemeTone,
         bubble: NXThemeBubble = NXThemeBubble(),
         typeface: NXThemeTypeface = .system,
         wallpaper: String = "nexus") {
        self.format = format
        self.version = version
        self.id = id
        self.name = name
        self.author = author
        self.summary = summary
        self.category = category
        self.light = light
        self.dark = dark
        self.bubble = bubble
        self.typeface = typeface
        self.wallpaper = wallpaper
    }

    /// Фон темы тёмный — значит и превью показываем в её родной палитре,
    /// а не в той, что сейчас включена в системе.
    var prefersDark: Bool {
        NXColorMath.luminance(dark.background) < 0.28
    }

    var isAMOLED: Bool { category == .amoled }

    func matches(_ query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return true }
        return name.lowercased().contains(needle)
            || summary.lowercased().contains(needle)
            || author.lowercased().contains(needle)
            || category.title.lowercased().contains(needle)
    }

    /// Проверка перед сохранением и импортом. Всё, что приходит из файла,
    /// проходит через неё: диапазоны ограничены, обои обязаны существовать.
    func validate() throws {
        guard format == NXTheme.format else { throw NXThemeError.wrongFormat }
        guard version == NXTheme.currentVersion else { throw NXThemeError.unsupportedVersion }
        guard (1...48).contains(id.count),
              id.range(of: "^[a-z0-9][a-z0-9._-]*$", options: .regularExpression) != nil else {
            throw NXThemeError.invalidField("идентификатор темы")
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...40).contains(trimmedName.count) else {
            throw NXThemeError.invalidField("название (1–40 символов)")
        }
        guard author.count <= 40 else { throw NXThemeError.invalidField("автор (до 40 символов)") }
        guard summary.count <= 200 else { throw NXThemeError.invalidField("описание (до 200 символов)") }
        guard (4...30).contains(bubble.radius) else {
            throw NXThemeError.invalidField("радиус пузырей (4–30)")
        }
        guard (0.3...1).contains(bubble.opacity) else {
            throw NXThemeError.invalidField("прозрачность (0.3–1)")
        }
        guard NXChatBackgroundPreset.preset(id: wallpaper) != nil else {
            throw NXThemeError.invalidField("обои")
        }
        for tone in [light, dark] {
            for color in [tone.background, tone.surface, tone.accent, tone.bubbleIn,
                          tone.bubbleOut, tone.bubbleOutEnd, tone.text] where color > 0xFFFFFF {
                throw NXThemeError.invalidField("цвет")
            }
        }
    }

    var fileName: String {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return (base.isEmpty ? "nexus-theme" : base) + ".nexustheme"
    }

    // MARK: Встроенные

    static let nexus = NXTheme(
        id: "nexus",
        name: "NEXUS",
        summary: "Фирменная тема: нейтральные поверхности и индиго-акцент.",
        category: .minimal,
        light: NXThemeTone(background: 0xF6F6F9, surface: 0xFFFFFF, accent: 0x4E5AF2,
                           bubbleIn: 0xFFFFFF, bubbleOut: 0x4E5AF2, bubbleOutEnd: 0x6C4FF0,
                           text: 0x0C0E13),
        dark: NXThemeTone(background: 0x090B0F, surface: 0x14171E, accent: 0x8E96FF,
                          bubbleIn: 0x1B1F28, bubbleOut: 0x5A66FF, bubbleOutEnd: 0x7B6BFF,
                          text: 0xF5F6F9),
        bubble: NXThemeBubble(radius: 20, gradient: true, glass: false, opacity: 1),
        typeface: .system,
        wallpaper: "nexus"
    )
}

// MARK: - Ошибки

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

// MARK: - Готовая палитра

struct NXPalette {
    let bg: Color
    let bgDeep: Color
    let card: Color
    let cardAlt: Color
    let chatBg: Color
    let field: Color

    let bubbleIn: Color
    let bubbleOut: Color
    let bubbleOutEnd: Color
    let bubbleOutText: Color

    let text: Color
    let textSecondary: Color
    let textTertiary: Color
    let accent: Color
    let accentSolid: Color
    /// Текст и иконки поверх акцентной заливки: белый не всегда читается.
    let accentText: Color

    let bubbleRadius: CGFloat
    let bubbleGradient: Bool
    let bubbleGlass: Bool
    let bubbleOpacity: Double
    let typeface: Font.Design

    /// Динамическая палитра: светлые и тёмные значения выбирает система.
    static func make(_ theme: NXTheme) -> NXPalette {
        build(theme) { light, dark in Color.nx(light: light, dark: dark) }
    }

    /// Фиксированная палитра для превью: тема показывается в своей родной
    /// светлой или тёмной ипостаси, независимо от настроек устройства.
    static func flat(_ theme: NXTheme, dark: Bool) -> NXPalette {
        build(theme) { lightHex, darkHex in Color(hex: dark ? darkHex : lightHex) }
    }

    private static func build(_ theme: NXTheme,
                              pick: (UInt32, UInt32) -> Color) -> NXPalette {
        let l = theme.light
        let d = theme.dark

        let lightSecondary = NXColorMath.mix(l.text, l.background, 0.42)
        let darkSecondary = NXColorMath.mix(d.text, d.background, 0.42)
        let lightTertiary = NXColorMath.mix(l.text, l.background, 0.64)
        let darkTertiary = NXColorMath.mix(d.text, d.background, 0.64)

        let lightDeep = NXColorMath.mix(l.background, 0x000000, 0.05)
        let darkDeep = NXColorMath.mix(d.background, 0x000000, 0.45)
        let lightCardAlt = NXColorMath.mix(l.surface, l.background, 0.45)
        let darkCardAlt = NXColorMath.mix(d.surface, 0xFFFFFF, 0.05)
        let lightField = NXColorMath.mix(l.surface, l.text, 0.06)
        let darkField = NXColorMath.mix(d.surface, 0xFFFFFF, 0.07)
        let lightChat = NXColorMath.mix(l.background, l.surface, 0.35)
        let darkChat = NXColorMath.mix(d.background, d.surface, 0.5)

        let lightOutText = NXColorMath.readableText(
            on: NXColorMath.mix(l.bubbleOut, l.bubbleOutEnd, 0.5))
        let darkOutText = NXColorMath.readableText(
            on: NXColorMath.mix(d.bubbleOut, d.bubbleOutEnd, 0.5))

        return NXPalette(
            bg: pick(l.background, d.background),
            bgDeep: pick(lightDeep, darkDeep),
            card: pick(l.surface, d.surface),
            cardAlt: pick(lightCardAlt, darkCardAlt),
            chatBg: pick(lightChat, darkChat),
            field: pick(lightField, darkField),
            bubbleIn: pick(l.bubbleIn, d.bubbleIn),
            bubbleOut: pick(l.bubbleOut, d.bubbleOut),
            bubbleOutEnd: pick(l.bubbleOutEnd, d.bubbleOutEnd),
            bubbleOutText: pick(lightOutText, darkOutText),
            text: pick(l.text, d.text),
            textSecondary: pick(lightSecondary, darkSecondary),
            textTertiary: pick(lightTertiary, darkTertiary),
            accent: pick(l.accent, d.accent),
            accentSolid: pick(l.accent, d.accent),
            accentText: pick(NXColorMath.readableText(on: l.accent),
                             NXColorMath.readableText(on: d.accent)),
            bubbleRadius: CGFloat(theme.bubble.radius),
            bubbleGradient: theme.bubble.gradient,
            bubbleGlass: theme.bubble.glass,
            bubbleOpacity: theme.bubble.opacity,
            typeface: theme.typeface.design
        )
    }
}

// MARK: - Каталог

enum NXThemeCatalog {
    static let builtIn: [NXTheme] = [
        .nexus,
        NXTheme(id: "graphite", name: "Графит",
                summary: "Спокойная монохромная тема для работы.",
                category: .minimal,
                light: NXThemeTone(background: 0xF2F3F5, surface: 0xFFFFFF, accent: 0x445064,
                                   bubbleIn: 0xFFFFFF, bubbleOut: 0x445064, bubbleOutEnd: 0x5A6A82,
                                   text: 0x0D0F13),
                dark: NXThemeTone(background: 0x0A0B0D, surface: 0x15171B, accent: 0xADB8CA,
                                  bubbleIn: 0x1A1D22, bubbleOut: 0x3B4759, bubbleOutEnd: 0x55637A,
                                  text: 0xF2F3F5),
                bubble: NXThemeBubble(radius: 18, gradient: false, glass: false, opacity: 1),
                wallpaper: "granite"),
        NXTheme(id: "porcelain", name: "Фарфор",
                summary: "Тёплый белый, тонкие линии и антиква.",
                category: .light,
                light: NXThemeTone(background: 0xF8F7F4, surface: 0xFFFFFF, accent: 0x1F2937,
                                   bubbleIn: 0xFFFFFF, bubbleOut: 0x1F2937, bubbleOutEnd: 0x374151,
                                   text: 0x121417),
                dark: NXThemeTone(background: 0x0C0D10, surface: 0x16181D, accent: 0xE5E7EB,
                                  bubbleIn: 0x1B1E24, bubbleOut: 0x374151, bubbleOutEnd: 0x4B5563,
                                  text: 0xF7F7F5),
                bubble: NXThemeBubble(radius: 22, gradient: false, glass: false, opacity: 1),
                typeface: .serif,
                wallpaper: "snow"),
        NXTheme(id: "sand", name: "Песок",
                summary: "Тёплая премиальная палитра с мягким градиентом.",
                category: .premium,
                light: NXThemeTone(background: 0xF7F1E6, surface: 0xFFFBF4, accent: 0x9A6B3F,
                                   bubbleIn: 0xFFFBF4, bubbleOut: 0x9A6B3F, bubbleOutEnd: 0xB98A5C,
                                   text: 0x221A12),
                dark: NXThemeTone(background: 0x12100C, surface: 0x1C1813, accent: 0xD9B48A,
                                  bubbleIn: 0x241F18, bubbleOut: 0x8A5F38, bubbleOutEnd: 0xA97C4E,
                                  text: 0xF7EFE3),
                bubble: NXThemeBubble(radius: 20, gradient: true, glass: false, opacity: 1),
                typeface: .serif,
                wallpaper: "sunset"),
        NXTheme(id: "mint", name: "Мята",
                summary: "Свежий зелёный акцент и округлые формы.",
                category: .light,
                light: NXThemeTone(background: 0xEFF7F2, surface: 0xFFFFFF, accent: 0x0B8F63,
                                   bubbleIn: 0xFFFFFF, bubbleOut: 0x0B8F63, bubbleOutEnd: 0x17A97A,
                                   text: 0x0C1512),
                dark: NXThemeTone(background: 0x08120E, surface: 0x111C17, accent: 0x3ED39A,
                                  bubbleIn: 0x16241D, bubbleOut: 0x0F8F66, bubbleOutEnd: 0x1FAE7E,
                                  text: 0xEFF7F2),
                bubble: NXThemeBubble(radius: 20, gradient: true, glass: false, opacity: 1),
                typeface: .rounded,
                wallpaper: "mint"),
        NXTheme(id: "ocean", name: "Океан",
                summary: "Глубокий синий, ясные контрасты.",
                category: .light,
                light: NXThemeTone(background: 0xEEF4FA, surface: 0xFFFFFF, accent: 0x0B72CC,
                                   bubbleIn: 0xFFFFFF, bubbleOut: 0x0B72CC, bubbleOutEnd: 0x2E93E6,
                                   text: 0x0B1220),
                dark: NXThemeTone(background: 0x070E16, surface: 0x101A24, accent: 0x54B0FF,
                                  bubbleIn: 0x15212D, bubbleOut: 0x1268B5, bubbleOutEnd: 0x2C8CD8,
                                  text: 0xEEF4FA),
                bubble: NXThemeBubble(radius: 20, gradient: true, glass: false, opacity: 1),
                wallpaper: "sky"),
        NXTheme(id: "sunset", name: "Закат",
                summary: "Тёплый градиент от терракоты к янтарю.",
                category: .gradient,
                light: NXThemeTone(background: 0xFBF0EA, surface: 0xFFF9F5, accent: 0xD25A32,
                                   bubbleIn: 0xFFF9F5, bubbleOut: 0xD25A32, bubbleOutEnd: 0xE8894F,
                                   text: 0x1D120D),
                dark: NXThemeTone(background: 0x140C09, surface: 0x1F1511, accent: 0xFF9C72,
                                  bubbleIn: 0x281A14, bubbleOut: 0xC0502C, bubbleOutEnd: 0xE07B45,
                                  text: 0xFBF0EA),
                bubble: NXThemeBubble(radius: 21, gradient: true, glass: false, opacity: 1),
                typeface: .rounded,
                wallpaper: "sunset"),
        NXTheme(id: "berry", name: "Ягода",
                summary: "Насыщенный малиновый с мягким свечением.",
                category: .premium,
                light: NXThemeTone(background: 0xF9EFF5, surface: 0xFFFBFD, accent: 0xB3357F,
                                   bubbleIn: 0xFFFBFD, bubbleOut: 0xB3357F, bubbleOutEnd: 0xD45BA0,
                                   text: 0x1C0D16),
                dark: NXThemeTone(background: 0x130A10, surface: 0x1E1119, accent: 0xF07BBE,
                                  bubbleIn: 0x281721, bubbleOut: 0xA32F74, bubbleOutEnd: 0xC44E8E,
                                  text: 0xF9EFF5),
                bubble: NXThemeBubble(radius: 20, gradient: true, glass: false, opacity: 1),
                typeface: .rounded,
                wallpaper: "rose"),
        NXTheme(id: "midnight", name: "Полночь",
                summary: "Глубокий синий вечер, приглушённые поверхности.",
                category: .dark,
                light: NXThemeTone(background: 0xE9EDF6, surface: 0xFFFFFF, accent: 0x2E4A8F,
                                   bubbleIn: 0xFFFFFF, bubbleOut: 0x2E4A8F, bubbleOutEnd: 0x4666B8,
                                   text: 0x0B1020),
                dark: NXThemeTone(background: 0x060910, surface: 0x0F1624, accent: 0x7C9BFF,
                                  bubbleIn: 0x151E2E, bubbleOut: 0x3A56A8, bubbleOutEnd: 0x5474CC,
                                  text: 0xE9EDF6),
                bubble: NXThemeBubble(radius: 18, gradient: true, glass: false, opacity: 1),
                wallpaper: "midnight"),
        NXTheme(id: "amoled", name: "AMOLED",
                summary: "Чистый чёрный: экономит батарею на OLED-экранах.",
                category: .amoled,
                light: NXThemeTone(background: 0xF2F2F4, surface: 0xFFFFFF, accent: 0x2563EB,
                                   bubbleIn: 0xFFFFFF, bubbleOut: 0x2563EB, bubbleOutEnd: 0x3B82F6,
                                   text: 0x000000),
                dark: NXThemeTone(background: 0x000000, surface: 0x0A0A0C, accent: 0x4F8CFF,
                                  bubbleIn: 0x111114, bubbleOut: 0x1E5FD6, bubbleOutEnd: 0x3B82F6,
                                  text: 0xFFFFFF),
                bubble: NXThemeBubble(radius: 16, gradient: false, glass: false, opacity: 1),
                wallpaper: "midnight"),
        NXTheme(id: "carbon", name: "Карбон",
                summary: "Графитовые пузыри и серебряный акцент.",
                category: .dark,
                light: NXThemeTone(background: 0xEEF0F2, surface: 0xFFFFFF, accent: 0x3F4A58,
                                   bubbleIn: 0xFFFFFF, bubbleOut: 0x3F4A58, bubbleOutEnd: 0x556273,
                                   text: 0x0A0C0F),
                dark: NXThemeTone(background: 0x08090B, surface: 0x121417, accent: 0xC3CBD6,
                                  bubbleIn: 0x191C20, bubbleOut: 0x343C47, bubbleOutEnd: 0x4A5563,
                                  text: 0xF2F4F6),
                bubble: NXThemeBubble(radius: 14, gradient: false, glass: false, opacity: 1),
                wallpaper: "granite"),
        NXTheme(id: "glass", name: "Стекло",
                summary: "Полупрозрачные пузыри поверх мягких волн.",
                category: .glass,
                light: NXThemeTone(background: 0xEFF3FA, surface: 0xFFFFFF, accent: 0x5B7CFA,
                                   bubbleIn: 0xFFFFFF, bubbleOut: 0x5B7CFA, bubbleOutEnd: 0x7C93FF,
                                   text: 0x0D1220),
                dark: NXThemeTone(background: 0x080C14, surface: 0x121824, accent: 0x8FA5FF,
                                  bubbleIn: 0x1A2230, bubbleOut: 0x4A63D8, bubbleOutEnd: 0x6B82F0,
                                  text: 0xF2F5FB),
                bubble: NXThemeBubble(radius: 24, gradient: true, glass: true, opacity: 0.75),
                wallpaper: "waves"),
        NXTheme(id: "aurora", name: "Аврора",
                summary: "Фиолетово-бирюзовое сияние на тёмном небе.",
                category: .gradient,
                light: NXThemeTone(background: 0xEEF0FB, surface: 0xFFFFFF, accent: 0x6D4AE0,
                                   bubbleIn: 0xFFFFFF, bubbleOut: 0x6D4AE0, bubbleOutEnd: 0x22A7C4,
                                   text: 0x0D0A1A),
                dark: NXThemeTone(background: 0x070B14, surface: 0x101625, accent: 0xA78BFA,
                                  bubbleIn: 0x171E2E, bubbleOut: 0x6D4AE0, bubbleOutEnd: 0x22D3EE,
                                  text: 0xF1F3FA),
                bubble: NXThemeBubble(radius: 22, gradient: true, glass: false, opacity: 1),
                typeface: .rounded,
                wallpaper: "waves"),
        NXTheme(id: "linen", name: "Лён",
                summary: "Тихая бумажная палитра, строгая геометрия.",
                category: .light,
                light: NXThemeTone(background: 0xF4F1EA, surface: 0xFCFAF5, accent: 0x3F5B52,
                                   bubbleIn: 0xFCFAF5, bubbleOut: 0x3F5B52, bubbleOutEnd: 0x5C7A6E,
                                   text: 0x161A17),
                dark: NXThemeTone(background: 0x0D100E, surface: 0x171B18, accent: 0xA9C4B7,
                                  bubbleIn: 0x1E2420, bubbleOut: 0x3A544B, bubbleOutEnd: 0x526E62,
                                  text: 0xF4F1EA),
                bubble: NXThemeBubble(radius: 12, gradient: false, glass: false, opacity: 1),
                typeface: .serif,
                wallpaper: "lines")
    ]

    static func isBuiltIn(_ id: String) -> Bool {
        builtIn.contains { $0.id == id }
    }

    static func theme(id: String) -> NXTheme? {
        builtIn.first { $0.id == id }
    }
}

// MARK: - Хранилище

final class NXThemeStore: ObservableObject {
    static let shared = NXThemeStore()

    @Published private(set) var active: NXTheme
    @Published private(set) var custom: [NXTheme]
    /// Тема из ссылки, ждущая подтверждения. nil — показывать нечего.
    @Published var pendingImport: NXTheme?

    private(set) var palette: NXPalette
    private let defaults = UserDefaults.standard
    private enum Keys {
        static let active = "theme.active"
        static let custom = "theme.custom"
    }

    private init() {
        let decoded: [NXTheme] = {
            guard let data = UserDefaults.standard.data(forKey: Keys.custom),
                  let list = try? JSONDecoder().decode([NXTheme].self, from: data) else { return [] }
            return list
        }()
        let storedID = UserDefaults.standard.string(forKey: Keys.active) ?? NXTheme.nexus.id
        let resolved = NXThemeCatalog.theme(id: storedID)
            ?? decoded.first { $0.id == storedID }
            ?? NXTheme.nexus

        self.custom = decoded
        self.active = resolved
        self.palette = NXPalette.make(resolved)
    }

    var all: [NXTheme] {
        NXThemeCatalog.builtIn + custom
    }

    func theme(id: String) -> NXTheme? {
        all.first { $0.id == id }
    }

    func apply(_ theme: NXTheme) {
        active = theme
        palette = NXPalette.make(theme)
        defaults.set(theme.id, forKey: Keys.active)
        NXSettings.defaultChatBackground = theme.wallpaper
        // Store is read from view bodies, so it cannot itself be main-actor
        // isolated; the redraw signal is hopped explicitly.
        Task { @MainActor in NXAppearance.shared.bump() }
        AppearanceSync.shared.schedulePush()
    }

    @discardableResult
    func saveCustom(_ theme: NXTheme) -> NXTheme {
        var theme = theme
        if theme.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            theme.author = "Вы"
        }
        if let index = custom.firstIndex(where: { $0.id == theme.id }) {
            custom[index] = theme
        } else {
            custom.insert(theme, at: 0)
        }
        persistCustom()
        apply(theme)
        return theme
    }

    /// Тема, пришедшая с другого устройства. Не применяется сама по себе:
    /// решение «включить» принимает вызывающий код после проверки.
    func adoptRemote(_ theme: NXTheme) {
        guard !NXThemeCatalog.isBuiltIn(theme.id) else { return }
        if let index = custom.firstIndex(where: { $0.id == theme.id }) {
            guard custom[index] != theme else { return }
            custom[index] = theme
        } else {
            custom.insert(theme, at: 0)
        }
        persistCustom()
    }

    func deleteCustom(id: String) {
        custom.removeAll { $0.id == id }
        persistCustom()
        if active.id == id {
            apply(.nexus)
        }
    }

    func reset() {
        apply(.nexus)
    }

    /// Новая тема из редактора: встроенную нельзя перезаписать, поэтому
    /// получается пользовательская копия с собственным id.
    func draftCopy(of theme: NXTheme) -> NXTheme {
        var copy = theme
        if NXThemeCatalog.isBuiltIn(theme.id) {
            copy.id = "custom-" + UUID().uuidString.lowercased()
        }
        return copy
    }

    private func persistCustom() {
        guard let data = try? JSONEncoder().encode(custom) else { return }
        defaults.set(data, forKey: Keys.custom)
    }

    // MARK: Импорт и экспорт

    static let maxPackageBytes = 64 * 1024

    func decodePackage(_ data: Data) throws -> NXTheme {
        guard data.count <= Self.maxPackageBytes else { throw NXThemeError.tooLarge }
        let theme: NXTheme
        do {
            theme = try JSONDecoder().decode(NXTheme.self, from: data)
        } catch {
            throw NXThemeError.unreadable
        }
        try theme.validate()
        return theme
    }

    func encodePackage(_ theme: NXTheme) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(theme)
    }

    /// Возвращает тему, готовую к сохранению: чужой id не должен
    /// перезаписать встроенную тему или чужую пользовательскую.
    func prepareImported(_ theme: NXTheme) -> NXTheme {
        var result = theme
        if NXThemeCatalog.isBuiltIn(result.id) || custom.contains(where: { $0.id == result.id && $0.name != result.name }) {
            result.id = "custom-" + UUID().uuidString.lowercased()
        }
        return result
    }

    /// Установка из ссылки nexus://theme/<base64url>.
    func theme(fromLink url: URL) -> NXTheme? {
        guard url.scheme?.lowercased() == "nexus", url.host?.lowercased() == "theme" else {
            return nil
        }
        var payload = url.lastPathComponent
        guard !payload.isEmpty, payload != "/" else { return nil }
        payload = payload.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              data.count <= Self.maxPackageBytes,
              let theme = try? decodePackage(data) else { return nil }
        return theme
    }

    func shareLink(for theme: NXTheme) -> URL? {
        // Компактно, без отступов: ссылка должна помещаться в QR-код.
        guard let data = try? JSONEncoder().encode(theme) else { return nil }
        let encoded = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "nexus://theme/" + encoded)
    }
}

// MARK: - Файл темы

extension UTType {
    /// Собственный тип файла темы. Объявлен в Info.plist, поэтому «Файлы»
    /// показывают его как документ NEXUS, а не как безымянный JSON.
    static var nexusTheme: UTType {
        UTType(exportedAs: "com.nexus.theme", conformingTo: .json)
    }
}

struct NXThemeDocument: FileDocument {
    static var readableContentTypes: [UTType] {
        [.nexusTheme, .json]
    }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw NXThemeError.unreadable
        }
        data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
