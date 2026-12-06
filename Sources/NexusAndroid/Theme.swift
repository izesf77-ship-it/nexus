//
//  Theme.swift
//  NexusAndroid
//
//  Палитра NEXUS, перенесённая из ios/Nexus/Design/NexusTheme.swift. Значения
//  те же: индиго → фиолетовый → циан в градиенте бренда и нейтрали, которые не
//  спорят с содержимым переписки.
//
//  На iOS цвета динамические (`UIColor(dynamicProvider:)`), на Android такого
//  механизма нет, поэтому оттенок выбирается явно из схемы. Палитра — значение,
//  а не набор статических констант: так её видно целиком в одном месте.
//

import SwiftUI

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

struct NXPalette {
    let bg: Color
    let card: Color
    let field: Color
    let text: Color
    let textSecondary: Color
    let textTertiary: Color
    let accent: Color
    let accentSolid: Color
    let danger: Color
    let online: Color
    let hairline: Color
    let accentSoft: Color
    let bubbleIn: Color
    let bubbleOut: Color
    let bubbleOutText: Color

    init(dark: Bool) {
        bg = Color(hex: dark ? 0x0B0C10 : 0xF7F7FA)
        card = Color(hex: dark ? 0x14161C : 0xFFFFFF)
        field = Color(hex: dark ? 0x1B1E26 : 0xEFF0F4)
        text = Color(hex: dark ? 0xF2F3F7 : 0x12141A)
        textSecondary = Color(hex: dark ? 0x9AA1AF : 0x6B7280)
        textTertiary = Color(hex: dark ? 0x6B7280 : 0x9CA3AF)
        accent = Color(hex: dark ? 0x8B87FF : 0x4F46E5)
        accentSolid = Color(hex: dark ? 0x6D67F5 : 0x4F46E5)
        danger = Color(hex: dark ? 0xFF6369 : 0xDC3A40)
        online = Color(hex: dark ? 0x35D07F : 0x14A06A)
        hairline = Color(hex: dark ? 0xF2F3F7 : 0x12141A).opacity(0.07)
        accentSoft = Color(hex: dark ? 0x8B87FF : 0x4F46E5).opacity(0.12)
        bubbleIn = Color(hex: dark ? 0x1B1E26 : 0xFFFFFF)
        bubbleOut = Color(hex: dark ? 0x3B34A8 : 0x4F46E5)
        bubbleOutText = .white
    }
}

extension NXPalette {
    static var brandGradient: LinearGradient {
        LinearGradient(colors: [Color(hex: 0x4F46E5), Color(hex: 0x7C3AED), Color(hex: 0x22D3EE)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// Палитра, доступная в окружении: `@Environment(\.nx) private var p`.
private struct NXPaletteKey: EnvironmentKey {
    static let defaultValue = NXPalette(dark: false)
}

extension EnvironmentValues {
    var nx: NXPalette {
        get { self[NXPaletteKey.self] }
        set { self[NXPaletteKey.self] = newValue }
    }
}

extension View {
    /// Ставит палитру по текущей схеме. Вызывается один раз на корне экрана.
    func nxThemed() -> some View {
        modifier(NXThemed())
    }
}

private struct NXThemed: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.environment(\.nx, NXPalette(dark: scheme == .dark))
    }
}
