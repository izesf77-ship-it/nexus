//
//  NexusTheme.swift
//  NEXUS
//
//  Единственный источник визуальных решений. Экраны не задают цвета,
//  радиусы и отступы «на месте» — только токены отсюда.
//
//  Палитра: тёплый светлый фон с лавандовым подтоном, глубокая графитовая
//  тема, один электрический индиго-акцент и циан для градиентов.
//

import SwiftUI
import UIKit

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

/// Акцентные схемы. Меняются в настройках и применяются ко всему приложению.
enum NXAccent: String, CaseIterable, Identifiable {
    case iris, ocean, mint, sunset, berry, graphite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .iris: return "Индиго"
        case .ocean: return "Океан"
        case .mint: return "Мята"
        case .sunset: return "Закат"
        case .berry: return "Ягода"
        case .graphite: return "Графит"
        }
    }

    var light: UInt32 {
        switch self {
        case .iris: return 0x5B5BF0
        case .ocean: return 0x0E7BD6
        case .mint: return 0x0E9F6E
        case .sunset: return 0xE0653A
        case .berry: return 0xC13D8E
        case .graphite: return 0x475467
        }
    }

    var dark: UInt32 {
        switch self {
        case .iris: return 0x8B8CFF
        case .ocean: return 0x4FB3FF
        case .mint: return 0x3DDC97
        case .sunset: return 0xFF9A6B
        case .berry: return 0xF07BC0
        case .graphite: return 0xA9B4C6
        }
    }

    var solid: UInt32 {
        switch self {
        case .iris: return 0x5B5BF0
        case .ocean: return 0x0E7BD6
        case .mint: return 0x0E9F6E
        case .sunset: return 0xD95B31
        case .berry: return 0xB2357F
        case .graphite: return 0x3D4A5C
        }
    }
}

/// Пользовательские настройки, от которых зависит отрисовка.
enum NXSettings {
    private static let defaults = UserDefaults.standard

    static var appearance: String {
        get { defaults.string(forKey: "appearance") ?? "light" }
        set { defaults.set(newValue, forKey: "appearance") }
    }

    static var accent: NXAccent {
        get { NXAccent(rawValue: defaults.string(forKey: "accent") ?? "") ?? .iris }
        set { defaults.set(newValue.rawValue, forKey: "accent") }
    }

    /// 0.9 / 1.0 / 1.15 — размер текста поверх Dynamic Type.
    static var textScale: Double {
        get {
            let value = defaults.double(forKey: "textScale")
            return value == 0 ? 1.0 : value
        }
        set { defaults.set(newValue, forKey: "textScale") }
    }

    static var animations: Bool {
        get { defaults.object(forKey: "animations") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "animations") }
    }

    static var haptics: Bool {
        get { defaults.object(forKey: "haptics") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "haptics") }
    }

    static var defaultChatBackground: String {
        get { defaults.string(forKey: "defaultChatBackground") ?? "nexus" }
        set { defaults.set(newValue, forKey: "defaultChatBackground") }
    }

    /// Пользователь подтвердил, что сохранил recovery key.
    static var recoveryConfirmed: Bool {
        get { defaults.bool(forKey: "recoveryConfirmed") }
        set { defaults.set(newValue, forKey: "recoveryConfirmed") }
    }
}

/// Наблюдаемый счётчик изменений оформления: RootView пересоздаёт дерево,
/// когда тема, акцент или масштаб текста меняются.
@MainActor
final class NXAppearance: ObservableObject {
    static let shared = NXAppearance()
    @Published private(set) var revision = 0

    func bump() {
        revision += 1
    }
}

enum NXColor {
    // Поверхности
    static let bg          = Color.nx(light: 0xF4F5FA, dark: 0x0A0C11)
    static let bgDeep      = Color.nx(light: 0xECEEF7, dark: 0x07090D)
    static let card        = Color.nx(light: 0xFFFFFF, dark: 0x151922)
    static let cardAlt     = Color.nx(light: 0xFAFBFF, dark: 0x1A1F2A)
    static let chatBg      = Color.nx(light: 0xEEF1F8, dark: 0x0B0E14)
    static let field       = Color.nx(light: 0xEBEEF6, dark: 0x1B202B)
    static let bubbleIn    = Color.nx(light: 0xFFFFFF, dark: 0x1C2230)
    static let bubbleOut   = Color.nx(light: 0x5B5BF0, dark: 0x6E6FFF)
    static let bubbleOutEnd = Color.nx(light: 0x7B5BF0, dark: 0x8B6BFF)

    // Текст
    static let text          = Color.nx(light: 0x0E1015, dark: 0xF4F6FA)
    static let textSecondary = Color.nx(light: 0x6B7280, dark: 0x9AA3B2)
    static let textTertiary  = Color.nx(light: 0x9CA3AF, dark: 0x5C6472)

    // Служебное
    static let separator = Color.nx(light: 0x0E1015, dark: 0xFFFFFF).opacity(0.07)

    // Computed, not stored: the accent is a user setting, and a `static let`
    // would freeze the value chosen at first launch.
    static var accent: Color {
        let accent = NXSettings.accent
        return Color.nx(light: accent.light, dark: accent.dark)
    }

    static var accentSolid: Color {
        Color(hex: NXSettings.accent.solid)
    }

    static var accentSoft: Color {
        accent.opacity(0.12)
    }
    static let online = Color.nx(light: 0x18A957, dark: 0x35D07F)
    static let danger = Color.nx(light: 0xE5484D, dark: 0xFF6369)
    static let warning = Color.nx(light: 0xB7791F, dark: 0xF5B84B)

    static let bubbleShadow = Color(hex: 0x101828).opacity(0.07)
    static let glassTint = Color.nx(light: 0xFFFFFF, dark: 0x161B24)

    /// Градиент бренда: индиго → фиолетовый → циан.
    static var brandGradient: LinearGradient {
        LinearGradient(
            colors: [Color(hex: 0x4F46E5), Color(hex: 0x7C3AED), Color(hex: 0x22D3EE)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static var accentGradient: LinearGradient {
        LinearGradient(
            colors: [accentSolid, bubbleOutEnd],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

// MARK: - Типографика

enum NXFont {
    /// Масштабирует размер под Dynamic Type и пользовательскую настройку.
    static func scaled(
        _ size: CGFloat,
        weight: Font.Weight = .regular,
        textStyle: UIFont.TextStyle = .body,
        design: Font.Design = .default
    ) -> Font {
        let base = UIFontMetrics(forTextStyle: textStyle).scaledValue(for: size)
        return .system(size: base * CGFloat(NXSettings.textScale), weight: weight, design: design)
    }

    static var largeTitle: Font { scaled(32, weight: .bold, textStyle: .largeTitle) }
    static var title: Font { scaled(24, weight: .semibold, textStyle: .title2) }
    static var sectionTitle: Font { scaled(13, weight: .semibold, textStyle: .footnote) }
    static var chatName: Font { scaled(16.5, weight: .semibold, textStyle: .body) }
    static var message: Font { scaled(16.5, weight: .regular, textStyle: .body) }
    static var preview: Font { scaled(14.5, weight: .regular, textStyle: .subheadline) }
    static var body: Font { scaled(16, weight: .regular, textStyle: .body) }
    static var bodyMedium: Font { scaled(16, weight: .medium, textStyle: .body) }
    static var caption: Font { scaled(13, weight: .regular, textStyle: .footnote) }
    static var captionMedium: Font { scaled(13, weight: .medium, textStyle: .footnote) }
    static var meta: Font { scaled(11, weight: .regular, textStyle: .caption2) }
    static var badge: Font { scaled(12.5, weight: .semibold, textStyle: .caption1) }
    static var button: Font { scaled(17, weight: .semibold, textStyle: .body) }
    static var mono: Font { scaled(15, weight: .medium, textStyle: .body, design: .monospaced) }
    static var monoSmall: Font { scaled(12, weight: .regular, textStyle: .footnote, design: .monospaced) }
}

// MARK: - Метрики

enum NXMetric {
    static let screenPadding: CGFloat = 18
    static let cardRadius: CGFloat = 22
    static let controlRadius: CGFloat = 16
    static let chipRadius: CGFloat = 14
    static let rowHeight: CGFloat = 72
    static let avatar: CGFloat = 54
    static let avatarSmall: CGFloat = 36
    static let bubbleRadius: CGFloat = 19
    static let bubbleJoin: CGFloat = 7
    static let bubbleMaxWidth: CGFloat = 310
    static let fieldHeight: CGFloat = 50
    static let tabBarHeight: CGFloat = 64
    static let sectionGap: CGFloat = 22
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

    private var fill: AnyShapeStyle {
        isOutgoing
            ? AnyShapeStyle(LinearGradient(colors: [NXColor.bubbleOut, NXColor.bubbleOutEnd],
                                           startPoint: .topLeading,
                                           endPoint: .bottomTrailing))
            : AnyShapeStyle(NXColor.bubbleIn)
    }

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
                    .fill(isOutgoing ? NXColor.bubbleOutEnd : NXColor.bubbleIn)
                    .frame(width: 9, height: 14)
                    .offset(x: isOutgoing ? 7 : -7)
            }
        }
        .shadow(color: isOutgoing ? Color(hex: 0x4F46E5).opacity(0.18) : NXColor.bubbleShadow,
                radius: isOutgoing ? 6 : 1,
                x: 0,
                y: isOutgoing ? 3 : 1)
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
        [0xF7B267, 0xEE7B5B], [0x7F9CF5, 0x5B5BF0], [0x38D07A, 0x1FA97A],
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
                    .frame(width: size * 0.26, height: size * 0.26)
                    .overlay { Circle().stroke(NXColor.bg, lineWidth: 3) }
                    .offset(x: 1, y: 1)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Карточки и строки

struct NXCard<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous)
                    .stroke(NXColor.separator, lineWidth: 1)
            }
    }
}

struct NXSectionHeader: View {
    let title: String

    var body: some View {
        Text(title.uppercased())
            .font(NXFont.sectionTitle)
            .tracking(0.8)
            .foregroundStyle(NXColor.textTertiary)
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
    }
}

struct NXIconTile: View {
    let systemName: String
    var tint: Color = NXColor.accent
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.31, style: .continuous))
    }
}

/// Строка внутри карточки: иконка, заголовок, подпись, трейлинг.
struct NXRow<Trailing: View>: View {
    let icon: String?
    let title: String
    var subtitle: String? = nil
    var tint: Color = NXColor.accent
    var showsChevron: Bool = false
    var destructive: Bool = false
    @ViewBuilder var trailing: Trailing

    init(icon: String? = nil,
         title: String,
         subtitle: String? = nil,
         tint: Color = NXColor.accent,
         showsChevron: Bool = false,
         destructive: Bool = false,
         @ViewBuilder trailing: () -> Trailing) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.tint = tint
        self.showsChevron = showsChevron
        self.destructive = destructive
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 12) {
            if let icon {
                NXIconTile(systemName: icon, tint: destructive ? NXColor.danger : tint)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(NXFont.body)
                    .foregroundStyle(destructive ? NXColor.danger : NXColor.text)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)
            trailing

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(NXColor.textTertiary)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}

/// Строка без трейлинга: отдельный init, иначе Swift не может вывести
/// `Trailing` из значения по умолчанию.
extension NXRow where Trailing == EmptyView {
    init(icon: String? = nil,
         title: String,
         subtitle: String? = nil,
         tint: Color = NXColor.accent,
         showsChevron: Bool = false,
         destructive: Bool = false) {
        self.init(icon: icon,
                  title: title,
                  subtitle: subtitle,
                  tint: tint,
                  showsChevron: showsChevron,
                  destructive: destructive,
                  trailing: { EmptyView() })
    }
}

struct NXDivider: View {
    var leading: CGFloat = 16
    var body: some View {
        Rectangle()
            .fill(NXColor.separator)
            .frame(height: 0.6)
            .padding(.leading, leading)
    }
}

// MARK: - Поля и поиск

struct NXTextField: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false
    var keyboard: UIKeyboardType = .default
    var contentType: UITextContentType? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(NXFont.captionMedium)
                .foregroundStyle(NXColor.textSecondary)

            Group {
                if secure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .font(NXFont.body)
            .keyboardType(keyboard)
            .textContentType(contentType)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(.horizontal, 16)
            .frame(height: NXMetric.fieldHeight)
            .background(NXColor.field, in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
                    .stroke(NXColor.separator, lineWidth: 1)
            }
        }
    }
}

struct NXSearchField: View {
    @Binding var text: String
    var placeholder: String = "Поиск"

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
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
        .padding(.horizontal, 13)
        .frame(height: 42)
        .background(NXColor.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
    }
}

// MARK: - Кнопки

struct NXPrimaryButtonStyle: ButtonStyle {
    var enabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(NXFont.button)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(
                LinearGradient(
                    colors: [
                        NXColor.accentSolid.opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.35),
                        NXColor.bubbleOutEnd.opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.35)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
            )
            .shadow(color: NXColor.accent.opacity(enabled ? 0.25 : 0), radius: 14, x: 0, y: 8)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct NXSecondaryButtonStyle: ButtonStyle {
    var enabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16.5, weight: .semibold))
            .foregroundStyle(enabled ? NXColor.text : NXColor.textTertiary)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(
                NXColor.field.opacity(configuration.isPressed ? 0.75 : 1),
                in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
            )
    }
}

/// Компактная стеклянная кнопка для тулбаров.
struct NXGlassButton: View {
    let systemName: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(NXColor.text)
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
                .overlay { Circle().stroke(NXColor.separator, lineWidth: 1) }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Бейджи и состояния

struct NXBadge: View {
    let count: Int

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(NXFont.badge)
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .frame(minWidth: 22, minHeight: 22)
            .background(NXColor.accentGradient, in: Capsule())
    }
}

struct NXEmptyState: View {
    let icon: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(NXColor.accentSoft)
                    .frame(width: 92, height: 92)
                Circle()
                    .stroke(NXColor.accent.opacity(0.18), lineWidth: 1)
                    .frame(width: 92, height: 92)
                Image(systemName: icon)
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(NXColor.accent)
            }

            VStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(NXColor.text)

                Text(message)
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 290)
                    .lineSpacing(2)
            }

            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(NXSecondaryButtonStyle())
                    .frame(maxWidth: 230)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
    }
}

struct NXErrorBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 15))
            Text(message)
                .font(NXFont.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(NXColor.danger)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NXColor.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct NXLoadingLabel: View {
    var text: String = "Соединяемся…"

    var body: some View {
        HStack(spacing: 9) {
            ProgressView().tint(NXColor.accent)
            Text(text)
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
        }
    }
}

/// Скелетон списка чатов.
struct NXChatSkeleton: View {
    var body: some View {
        VStack(spacing: 18) {
            ForEach(0..<7, id: \.self) { _ in
                HStack(spacing: 13) {
                    Circle().fill(NXColor.field).frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 8) {
                        RoundedRectangle(cornerRadius: 4).fill(NXColor.field).frame(width: 120, height: 12)
                        RoundedRectangle(cornerRadius: 4).fill(NXColor.field.opacity(0.7)).frame(width: 190, height: 10)
                    }
                    Spacer()
                }
                .padding(.horizontal, NXMetric.screenPadding)
            }
        }
        .padding(.top, 8)
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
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

    static func full(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMMM yyyy, HH:mm"
        return f.string(from: date)
    }
}

// MARK: - Бренд

/// Знак NEXUS: три узла, соединённые линиями. Читается и в 20 pt, и на
/// домашнем экране; не является копией чужого логотипа.
struct NexusMark: View {
    var size: CGFloat = 48
    var monochrome: Bool = false

    var body: some View {
        ZStack {
            if !monochrome {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(NXColor.brandGradient)
            }

            Canvas { context, canvasSize in
                let w = canvasSize.width
                let h = canvasSize.height
                let inset = w * 0.24
                let topY = h * 0.33
                let bottomY = h * 0.71
                let left = CGPoint(x: inset, y: topY)
                let right = CGPoint(x: w - inset, y: topY)
                let bottom = CGPoint(x: w / 2, y: bottomY)

                var path = Path()
                path.move(to: left)
                path.addLine(to: right)
                path.addLine(to: bottom)
                path.closeSubpath()

                context.stroke(
                    path,
                    with: .color(monochrome ? NXColor.text : .white),
                    style: StrokeStyle(lineWidth: w * 0.075, lineCap: .round, lineJoin: .round)
                )

                let node = w * 0.085
                for point in [left, right, bottom] {
                    let rect = CGRect(x: point.x - node, y: point.y - node,
                                      width: node * 2, height: node * 2)
                    context.fill(Path(ellipseIn: rect),
                                 with: .color(monochrome ? NXColor.text : .white))
                }

                // Центральный узел — акцентная точка бренда.
                let core = w * 0.045
                let center = CGPoint(x: w / 2, y: (topY * 2 + bottomY) / 3)
                let coreRect = CGRect(x: center.x - core, y: center.y - core,
                                      width: core * 2, height: core * 2)
                context.fill(Path(ellipseIn: coreRect),
                             with: .color(monochrome ? NXColor.text.opacity(0.55) : Color(hex: 0x22D3EE)))
            }
            .padding(size * 0.16)
        }
        .frame(width: size, height: size)
        .shadow(color: monochrome ? .clear : Color(hex: 0x4F46E5).opacity(0.3),
                radius: size * 0.18, x: 0, y: size * 0.1)
    }
}
