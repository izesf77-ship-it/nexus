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
