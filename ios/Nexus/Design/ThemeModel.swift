//
//  ThemeModel.swift
//  NEXUS
//
//  Тема как данные: формат пакета, палитры, форма пузырей, типографика.
//  Здесь нет ни одного типа SwiftUI — это важно, потому что файл входит в
//  общий модуль NexusCore, который собирается и под Android.
//

import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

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

    #if canImport(SwiftUI)
    var design: Font.Design {
        switch self {
        case .system: return .default
        case .rounded: return .rounded
        case .serif: return .serif
        }
    }
    #endif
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
                           bubbleIn: 0xFFFFFF, bubbleOut: 0xE1FFC7, bubbleOutEnd: 0xE1FFC7,
                           text: 0x0C0E13),
        dark: NXThemeTone(background: 0x090B0F, surface: 0x14171E, accent: 0x8E96FF,
                          bubbleIn: 0x212121, bubbleOut: 0x766AC8, bubbleOutEnd: 0x766AC8,
                          text: 0xF5F6F9),
        bubble: NXThemeBubble(radius: 15, gradient: false, glass: false, opacity: 1),
        typeface: .system,
        wallpaper: "nexus"
    )
}

// MARK: - Ошибки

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

enum NXThemePackage {
    static let maxPackageBytes = 64 * 1024

    static func decodePackage(_ data: Data) throws -> NXTheme {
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

    static func encodePackage(_ theme: NXTheme) throws -> Data {
        try theme.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(theme)
        guard data.count <= maxPackageBytes else { throw NXThemeError.tooLarge }
        return data
    }
}
