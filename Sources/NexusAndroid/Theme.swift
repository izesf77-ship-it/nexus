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
    /// Галочка подтверждённого аккаунта. Не акцент: знак платформы должен
    /// читаться одинаково при любом оформлении.
    let verified: Color
    let hairline: Color
    let accentSoft: Color
    let bubbleIn: Color
    let bubbleOut: Color
    let bubbleOutText: Color
    /// Тёмная тема сейчас. Нужен слоям, которые рисуют не палитрой, а
    /// градиентом: фон чата выбирает свою половину пресета по этому флагу.
    let isDark: Bool

    init(dark: Bool) {
        isDark = dark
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
        verified = Color(hex: 0x3390EC)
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

    /// Текст на акцентной плашке. Белый в обеих схемах: акцент достаточно
    /// тёмный, чтобы контраст держался без отдельного оттенка.
    var accentText: Color { Color.white }

    /// Линия-разделитель внутри карточки: на волосок светлее фона, но не
    /// рамка. На iOS это `NXColor.separator`.
    var separator: Color { text.opacity(0.08) }

    /// Тень капсулы переключателя режимов — та же, что у пузырей на iOS.
    var bubbleShadow: Color { Color(hex: 0x0B1020).opacity(0.05) }
}

/// Палитра, доступная в окружении: `@Environment(\.nx) var p`.
struct NXPaletteKey: EnvironmentKey {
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

struct NXThemed: ViewModifier {
    @Environment(\.colorScheme) var scheme

    func body(content: Content) -> some View {
        content.environment(\.nx, NXPalette(dark: scheme == .dark))
    }
}

// MARK: - Галочка подтверждённого аккаунта

/// Синий круг с белой птичкой — тот же знак, что на iOS.
///
/// Птичка собрана из двух капсул, а не из `Path.stroke`: капсулы дают тот же
/// силуэт с круглыми концами и одинаково рисуются в SkipUI и SwiftUI. Размер
/// задаётся диаметром, поэтому знак не зависит от кегля шрифта и остаётся
/// чётким в списке чатов и в профиле. Клиент только рисует флаг с сервера:
/// из имени или аватара знак не выводится никогда.
struct NXVerifiedBadge: View {
    @Environment(\.nx) var p
    var size: CGFloat = 12
    /// На исходящем пузыре синий сливается с индиго — белое кольцо
    /// возвращает границу, не меняя цвет знака.
    var onAccent: Bool = false

    static func size(forText textSize: CGFloat) -> CGFloat {
        max(9, (textSize * 0.75).rounded())
    }

    private static let a = CGPoint(x: 0.280, y: 0.525)
    private static let b = CGPoint(x: 0.425, y: 0.665)
    private static let c = CGPoint(x: 0.735, y: 0.335)
    private static let stroke: CGFloat = 0.115

    var body: some View {
        let width = max(1.2, size * Self.stroke)
        ZStack {
            // Круг задаёт размер стека: у капсул он свой, и без этого
            // ZStack сжался бы до птички, а не до диаметра знака.
            Circle()
                .fill(p.verified)
                .frame(width: size, height: size)
            capsule(Self.a, Self.b, width: width)
            capsule(Self.b, Self.c, width: width)
        }
        .frame(width: size, height: size)
        .overlay {
            if onAccent {
                Circle().stroke(Color.white.opacity(0.9),
                                lineWidth: max(0.8, size * 0.07))
            }
        }
        .accessibilityLabel("Подтверждённый аккаунт")
    }

    private func capsule(_ from: CGPoint, _ to: CGPoint, width: CGFloat) -> some View {
        let dx = (to.x - from.x) * size
        let dy = (to.y - from.y) * size
        let length = CGFloat(hypot(Double(dx), Double(dy))) + width
        return Capsule()
            .fill(Color.white)
            .frame(width: length, height: width)
            .rotationEffect(.radians(atan2(Double(dy), Double(dx))))
            .offset(x: (from.x + to.x) / 2 * size - size / 2,
                    y: (from.y + to.y) / 2 * size - size / 2)
    }
}
