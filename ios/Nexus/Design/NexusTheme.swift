//
//  NexusTheme.swift
//  NEXUS
//
//  Светлая тема по умолчанию: мягкий фон, белые бабблы, один акцент.
//  Тёмная — не «чёрная», а приглушённая, чтобы не резала глаз.
//
//  Правило: экраны не задают цвета и отступы «на месте». Всё отсюда.
//

import SwiftUI

// MARK: - Цвет

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(uiColor: UIColor(hex: hex))
    }

    /// Пара «светлая / тёмная» из одного места.
    static func nx(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light)
        })
    }
}

enum NXColor {
    // Поверхности
    static let bg          = Color.nx(light: 0xF6F7FB, dark: 0x0F1116)
    static let card        = Color.nx(light: 0xFFFFFF, dark: 0x181B22)
    static let chatBg      = Color.nx(light: 0xEDF0F8, dark: 0x0C0E13)
    static let field       = Color.nx(light: 0xECEEF6, dark: 0x1C1F27)
    static let bubbleIn    = Color.nx(light: 0xFFFFFF, dark: 0x1C1F27)
    static let bubbleOut   = Color.nx(light: 0x4C7BFF, dark: 0x5B7CFA)

    // Текст
    static let text        = Color.nx(light: 0x111319, dark: 0xF2F4F8)
    static let textSecondary = Color.nx(light: 0x757C8A, dark: 0x9098A6)
    static let textTertiary  = Color.nx(light: 0xA3A9B6, dark: 0x5E6573)

    // Служебное
    static let separator   = Color.nx(light: 0x111319, dark: 0xFFFFFF).opacity(0.07)
    static let accent      = Color.nx(light: 0x3E6DF6, dark: 0x6E8CFF)
    static let accentSolid = Color.nx(light: 0x4C7BFF, dark: 0x5B7CFA)
    static let accentSoft  = Color.nx(light: 0x3E6DF6, dark: 0x6E8CFF).opacity(0.10)
    static let online      = Color.nx(light: 0x2FBF71, dark: 0x38D07A)
    static let danger      = Color.nx(light: 0xE5484D, dark: 0xFF5A5F)

    static let bubbleShadow = Color(hex: 0x101828).opacity(0.06)
}

// MARK: - Типографика

enum NXFont {
    static let largeTitle = Font.system(size: 30, weight: .bold)
    static let title      = Font.system(size: 22, weight: .semibold)
    static let chatName   = Font.system(size: 16.5, weight: .semibold)
    static let message    = Font.system(size: 16.5, weight: .regular)
    static let preview    = Font.system(size: 15, weight: .regular)
    static let body       = Font.system(size: 16, weight: .regular)
    static let caption    = Font.system(size: 13, weight: .regular)
    static let meta       = Font.system(size: 11, weight: .regular)
    static let badge      = Font.system(size: 12.5, weight: .semibold)
}

// MARK: - Метрики

enum NXMetric {
    static let rowHeight: CGFloat = 72
    static let avatar: CGFloat = 54
    static let avatarSmall: CGFloat = 36
    static let bubbleRadius: CGFloat = 18
    static let bubbleJoin: CGFloat = 6
    static let bubbleMaxWidth: CGFloat = 302
    static let fieldHeight: CGFloat = 40
    static let screenPadding: CGFloat = 16
}

// MARK: - Формы

struct BubbleTail: Shape {
    var isOutgoing: Bool

    func path(in rect: CGRect) -> Path {
        var p = Path()
        if isOutgoing {
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.minY),
                           control: CGPoint(x: rect.minX + 3, y: rect.maxY - 6))
        } else {
            p.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY),
                           control: CGPoint(x: rect.maxX - 3, y: rect.maxY - 6))
        }
        p.closeSubpath()
        return p
    }
}

struct BubbleBackground: View {
    var isOutgoing: Bool
    var isFirstInGroup: Bool
    var isLastInGroup: Bool

    private var fill: Color { isOutgoing ? NXColor.bubbleOut : NXColor.bubbleIn }

    var body: some View {
        let r = NXMetric.bubbleRadius
        let j = NXMetric.bubbleJoin

        UnevenRoundedRectangle(
            topLeadingRadius: isOutgoing ? r : (isFirstInGroup ? r : j),
            bottomLeadingRadius: isOutgoing ? r : j,
            bottomTrailingRadius: isOutgoing ? j : r,
            topTrailingRadius: isOutgoing ? (isFirstInGroup ? r : j) : r,
            style: .continuous
        )
        .fill(fill)
        .overlay(alignment: isOutgoing ? .bottomTrailing : .bottomLeading) {
            if isLastInGroup {
                BubbleTail(isOutgoing: isOutgoing)
                    .fill(fill)
                    .frame(width: 9, height: 14)
                    .offset(x: isOutgoing ? 7 : -7)
            }
        }
        .shadow(color: isOutgoing ? .clear : NXColor.bubbleShadow, radius: 1, x: 0, y: 1)
    }
}

// MARK: - Аватар

struct AvatarView: View {
    let name: String
    var size: CGFloat = NXMetric.avatar
    var online: Bool = false

    private var initials: String {
        let letters = name.split(separator: " ")
            .prefix(2)
            .compactMap { $0.first }
            .map(String.init)
            .joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    private static let palettes: [[UInt32]] = [
        [0xF7B267, 0xEE7B5B], [0x7F9CF5, 0x5B7CFA], [0x38D07A, 0x1FA97A],
        [0xC084FC, 0x8B5CF6], [0x67E8F9, 0x3B82F6], [0xFCD34D, 0xF59E0B],
        [0x94A3B8, 0x64748B], [0xFB7185, 0xE11D48]
    ]

    private var colors: [Color] {
        var hash = 0
        for scalar in name.unicodeScalars {
            hash = (hash &* 31 &+ Int(scalar.value)) & 0x7FFF_FFFF
        }
        let pair = AvatarView.palettes[hash % AvatarView.palettes.count]
        return [Color(hex: pair[0]), Color(hex: pair[1])]
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Circle()
                .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: size, height: size)
                .overlay {
                    Text(initials)
                        .font(.system(size: size * 0.36, weight: .semibold))
                        .foregroundStyle(.white)
                }

            if online {
                Circle()
                    .fill(NXColor.online)
                    .frame(width: size * 0.28, height: size * 0.28)
                    .overlay { Circle().stroke(NXColor.bg, lineWidth: 3) }
                    .offset(x: 1, y: 1)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Мелкие элементы

struct UnreadBadge: View {
    let count: Int

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(NXFont.badge)
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .frame(minWidth: 22, minHeight: 22)
            .background(NXColor.accentSolid, in: Capsule())
    }
}

struct SearchField: View {
    @Binding var text: String
    var placeholder: String = "Поиск"

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(NXColor.textTertiary)

            TextField(placeholder, text: $text)
                .font(NXFont.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(NXColor.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(NXColor.field, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    var enabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(
                NXColor.accentSolid.opacity(enabled ? (configuration.isPressed ? 0.86 : 1) : 0.35),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    var enabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(enabled ? NXColor.accent : NXColor.textTertiary)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(
                NXColor.field.opacity(configuration.isPressed ? 0.7 : 1),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(NXColor.textTertiary)
                .frame(width: 76, height: 76)
                .background(NXColor.field, in: RoundedRectangle(cornerRadius: 24, style: .continuous))

            Text(title)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(NXColor.text)

            Text(message)
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)

            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(SecondaryButtonStyle())
                    .frame(maxWidth: 220)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Форматирование

enum NXDate {
    static let time: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "HH:mm"
        return f
    }()

    static func timeString(_ date: Date) -> String {
        time.string(from: date)
    }

    /// «21:04» для сегодня, «Вчера», иначе дата.
    static func listStamp(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return time.string(from: date) }
        if cal.isDateInYesterday(date) { return "Вчера" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM"
        return f.string(from: date)
    }

    static func dayHeader(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Сегодня" }
        if cal.isDateInYesterday(date) { return "Вчера" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMMM"
        return f.string(from: date)
    }
}
