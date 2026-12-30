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
            accentText: pick(NXColorMath.readableTextStrict(on: l.accent),
                             NXColorMath.readableTextStrict(on: d.accent)),
            bubbleRadius: CGFloat(theme.bubble.radius),
            bubbleGradient: theme.bubble.gradient,
            bubbleGlass: theme.bubble.glass,
            bubbleOpacity: theme.bubble.opacity,
            typeface: theme.typeface.design
        )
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

    static let maxPackageBytes = NXThemePackage.maxPackageBytes

    func decodePackage(_ data: Data) throws -> NXTheme {
        try NXThemePackage.decodePackage(data)
    }

    func encodePackage(_ theme: NXTheme) throws -> Data {
        try NXThemePackage.encodePackage(theme)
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
