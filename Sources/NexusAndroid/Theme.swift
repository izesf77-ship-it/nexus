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
import NexusCore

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
    var bubbleIn: Color
    var bubbleOut: Color
    var bubbleOutText: Color
    /// Тёмная тема сейчас. Нужен слоям, которые рисуют не палитрой, а
    /// градиентом: фон чата выбирает свою половину пресета по этому флагу.
    let isDark: Bool

    let accentText: Color
    var bubbleInText: Color
    var bubbleOutEnd: Color
    let bubbleRadius: CGFloat
    let bubbleOpacity: Double
    private let typeface: Font.Design
    private let textScale: CGFloat

    /// iOS NXFont uses the chosen scale and typeface outside chat bubbles as well.
    func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size * textScale, weight: weight, design: typeface)
    }

    var messageFont: Font { font(16.5) }

    init(dark: Bool, theme: NXTheme = .nexus, scale: Double = 1) {
        isDark = dark
        let tone = dark ? theme.dark : theme.light
        bg = Color(hex: tone.background)
        card = Color(hex: tone.surface)
        field = Color(hex: NXColorMath.mix(tone.surface, dark ? 0xFFFFFF : tone.text, dark ? 0.07 : 0.06))
        text = Color(hex: tone.text)
        textSecondary = Color(hex: NXColorMath.mix(tone.text, tone.background, 0.42))
        textTertiary = Color(hex: NXColorMath.mix(tone.text, tone.background, 0.64))
        accent = Color(hex: tone.accent)
        accentSolid = Color(hex: tone.accent)
        accentText = Color(hex: NXColorMath.readableTextStrict(on: tone.accent))
        danger = Color(hex: dark ? 0xFF6369 : 0xDC3A40)
        online = Color(hex: dark ? 0x35D07F : 0x14A06A)
        verified = Color(hex: 0x3390EC)
        hairline = Color(hex: tone.text).opacity(0.06)
        accentSoft = Color(hex: tone.accent).opacity(0.11)
        bubbleIn = Color(hex: tone.bubbleIn)
        bubbleOut = Color(hex: tone.bubbleOut)
        let end = theme.bubble.gradient ? tone.bubbleOutEnd : tone.bubbleOut
        bubbleOutEnd = Color(hex: end)
        bubbleInText = Color(hex: NXColorMath.readableTextStrict(on: tone.bubbleIn))
        bubbleOutText = Color(hex: NXColorMath.readableTextStrict(on: NXColorMath.mix(tone.bubbleOut, end, 0.5)))
        bubbleRadius = CGFloat(theme.bubble.radius)
        bubbleOpacity = theme.bubble.glass ? min(0.88, theme.bubble.opacity) : theme.bubble.opacity
        textScale = CGFloat(scale)
        switch theme.typeface {
        case .system: typeface = .default
        case .rounded: typeface = .rounded
        case .serif: typeface = .serif
        }
    }

    func chatColors(_ style: AndroidChatStyle) -> NXPalette {
        guard style.colors != nil || style.outgoingHex != nil || style.incomingHex != nil else { return self }
        var result = self
        if let id = style.colors, let theme = NXThemeCatalog.builtIn.first(where: { $0.id == id }) {
            let colors = NXPalette(dark: isDark, theme: theme)
            result.bubbleIn = colors.bubbleIn
            result.bubbleInText = colors.bubbleInText
            result.bubbleOut = colors.bubbleOut
            result.bubbleOutEnd = colors.bubbleOutEnd
            result.bubbleOutText = colors.bubbleOutText
        }
        if let start = style.outgoingHex {
            result.bubbleOut = Color(hex: start)
            result.bubbleOutEnd = Color(hex: style.outgoingHexEnd ?? start)
            result.bubbleOutText = Color(hex: NXBubbleContrast.outgoing(start, end: style.outgoingHexEnd).text)
        }
        if let incoming = style.incomingHex {
            result.bubbleIn = Color(hex: incoming)
            result.bubbleInText = Color(hex: NXColorMath.readableTextStrict(on: incoming))
        }
        return result
    }

    func bubbleFill(mine: Bool) -> LinearGradient {
        LinearGradient(colors: mine ? [bubbleOut, bubbleOutEnd] : [bubbleIn, bubbleIn],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

extension NXPalette {
    static var brandGradient: LinearGradient {
        LinearGradient(colors: [Color(hex: 0x4F46E5), Color(hex: 0x7C3AED), Color(hex: 0x22D3EE)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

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
    func nxThemed(theme: NXTheme = .nexus) -> some View {
        modifier(NXThemed(theme: theme))
    }
}

struct NXThemed: ViewModifier {
    let theme: NXTheme
    @Environment(\.colorScheme) var scheme
    @AppStorage("nexus.text.scale") private var scale = 1.0
    @AppStorage("nexus.appearance.mode") private var mode = "system"
    private var overrideScheme: ColorScheme? {
        if mode == "dark" { return .dark }
        if mode == "light" { return .light }
        return nil
    }

    func body(content: Content) -> some View {
        content.environment(\.nx, NXPalette(dark: (overrideScheme ?? scheme) == .dark, theme: theme, scale: scale))
            .preferredColorScheme(overrideScheme)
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
