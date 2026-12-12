//
//  NexusTheme.swift
//  NEXUS
//
//  Единственный источник визуальных решений: цвет, типографика, метрики,
//  движение и базовые компоненты. Экраны не задают размеры «на месте».
//
//  Направление — сдержанный премиальный минимализм: почти нейтральные
//  поверхности, один акцент, тонкие обводки вместо теней и стекло только
//  там, где оно отделяет слой (навигация, шапка диалога, композер).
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
        case .iris: return 0x4E5AF2
        case .ocean: return 0x0B72CC
        case .mint: return 0x0B8F63
        case .sunset: return 0xD25A32
        case .berry: return 0xB3357F
        case .graphite: return 0x445064
        }
    }

    var dark: UInt32 {
        switch self {
        case .iris: return 0x8E96FF
        case .ocean: return 0x54B0FF
        case .mint: return 0x3ED39A
        case .sunset: return 0xFF9C72
        case .berry: return 0xF07BBE
        case .graphite: return 0xADB8CA
        }
    }

    var solid: UInt32 {
        switch self {
        case .iris: return 0x4E5AF2
        case .ocean: return 0x0B72CC
        case .mint: return 0x0B8F63
        case .sunset: return 0xC9502A
        case .berry: return 0xA32F74
        case .graphite: return 0x3B4759
        }
    }
}

/// Пользовательские настройки, от которых зависит отрисовка.
enum NXSettings {
    private static let defaults = UserDefaults.standard

    static var appearance: String {
        get { defaults.string(forKey: "appearance") ?? "system" }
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
    // Все токены читаются из активной темы. Значения вычисляются, а не
    // замораживаются при первом обращении: смена темы должна менять уже
    // нарисованные экраны, а не только новые.
    private static var p: NXPalette { NXThemeStore.shared.palette }

    // Поверхности
    static var bg: Color { p.bg }
    static var bgDeep: Color { p.bgDeep }
    static var card: Color { p.card }
    static var cardAlt: Color { p.cardAlt }
    static var chatBg: Color { p.chatBg }
    static var field: Color { p.field }
    static var bubbleIn: Color { p.bubbleIn }
    static var bubbleOut: Color { p.bubbleOut }
    static var bubbleOutEnd: Color { p.bubbleOutEnd }

    // Текст
    static var text: Color { p.text }
    static var textSecondary: Color { p.textSecondary }
    static var textTertiary: Color { p.textTertiary }

    /// Цвет текста внутри исходящего пузыря. Считается по яркости заливки:
    /// светлые акценты получают тёмный текст вместо нечитаемого белого.
    static var bubbleOutText: Color { p.bubbleOutText }
    static var bubbleOutMeta: Color { p.bubbleOutText.opacity(0.72) }

    // Служебное
    static var separator: Color { p.text.opacity(0.08) }
    static var hairline: Color { p.text.opacity(0.06) }

    static var accent: Color { p.accent }
    static var accentSolid: Color { p.accentSolid }
    static var accentText: Color { p.accentText }
    static var accentSoft: Color { p.accent.opacity(0.11) }

    static var bubbleRadius: CGFloat { p.bubbleRadius }
    static var bubbleGradient: Bool { p.bubbleGradient }
    static var bubbleGlass: Bool { p.bubbleGlass }
    static var bubbleOpacity: Double { p.bubbleOpacity }
    static var fontDesign: Font.Design { p.typeface }

    static let online = Color.nx(light: 0x14A06A, dark: 0x35D07F)
    static let danger = Color.nx(light: 0xDC3A40, dark: 0xFF6369)
    static let warning = Color.nx(light: 0xB7791F, dark: 0xF5B84B)

    /// Галочка подтверждённого аккаунта. Цвет намеренно не берётся из акцента
    /// темы: подтверждение — обещание платформы, а не украшение, и знак должен
    /// выглядеть одинаково при любом оформлении. #3390EC даёт 3.3:1 к белому —
    /// этого достаточно для графического знака (WCAG 1.4.11), но не для текста.
    static let verified = Color.nx(light: 0x3390EC, dark: 0x3390EC)

    static let bubbleShadow = Color(hex: 0x0B1020).opacity(0.05)
    static var glassTint: Color { p.card }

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
        design: Font.Design? = nil
    ) -> Font {
        let base = UIFontMetrics(forTextStyle: textStyle).scaledValue(for: size)
        return .system(size: base * CGFloat(NXSettings.textScale),
                       weight: weight,
                       design: design ?? NXColor.fontDesign)
    }

    static var largeTitle: Font { scaled(32, weight: .bold, textStyle: .largeTitle) }
    static var title: Font { scaled(23, weight: .semibold, textStyle: .title2) }
    static var headline: Font { scaled(18, weight: .semibold, textStyle: .headline) }
    static var sectionTitle: Font { scaled(12.5, weight: .semibold, textStyle: .footnote) }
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
    static let cardRadius: CGFloat = 20
    static let controlRadius: CGFloat = 14
    static let chipRadius: CGFloat = 12
    static let rowHeight: CGFloat = 64
    static let avatar: CGFloat = 52
    static let avatarSmall: CGFloat = 36
    /// Радиус приходит из темы: у «Карбона» и «Льна» пузыри строже,
    /// у «Стекла» — заметно круглее.
    static var bubbleRadius: CGFloat { NXColor.bubbleRadius }
    static let bubbleJoin: CGFloat = 8
    static let bubbleMaxWidth: CGFloat = 320
    static let fieldHeight: CGFloat = 52
    static let tabBarHeight: CGFloat = 60
    static let sectionGap: CGFloat = 24
}

// MARK: - Движение

enum NXMotion {
    static let quick = Animation.easeOut(duration: 0.16)
    static let smooth = Animation.spring(response: 0.34, dampingFraction: 0.88)
    static let gentle = Animation.easeInOut(duration: 0.22)

    /// Пользователь может выключить анимации; тогда переходы мгновенные.
    static func enabled(_ animation: Animation) -> Animation? {
        NXSettings.animations ? animation : nil
    }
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

/// Пузырь с независимыми радиусами углов: внутри цепочки сторона
/// отправителя прижимается к 6 pt, как в Telegram.
struct NXBubbleShape: Shape {
    var topLeft: CGFloat
    var topRight: CGFloat
    var bottomLeft: CGFloat
    var bottomRight: CGFloat

    func path(in rect: CGRect) -> Path {
        let limit = min(rect.width, rect.height) / 2
        let tl = min(topLeft, limit)
        let tr = min(topRight, limit)
        let bl = min(bottomLeft, limit)
        let br = min(bottomRight, limit)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        p.addArc(center: CGPoint(x: rect.maxX - tr, y: rect.minY + tr),
                 radius: tr, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        p.addArc(center: CGPoint(x: rect.maxX - br, y: rect.maxY - br),
                 radius: br, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
        p.addArc(center: CGPoint(x: rect.minX + bl, y: rect.maxY - bl),
                 radius: bl, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
        p.addArc(center: CGPoint(x: rect.minX + tl, y: rect.minY + tl),
                 radius: tl, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        return p
    }
}

// MARK: - Цвета пузырей

/// Цвета пузырей конкретного чата. Отличаются от токенов темы только когда
/// человек выбрал индивидуальные цвета в оформлении переписки; nil — ровно
/// прежнее поведение (тема, градиент, стекло, прозрачность).
struct NXBubbleStyle: Equatable, Sendable {
    var outgoingHex: UInt32?
    /// Второй цвет градиента исходящих. nil — плоская заливка. Градиент имеет
    /// смысл только при своём цвете: у темы его включает сама тема, и
    /// перекрывать её настройкой чата было бы неявно.
    var outgoingHexEnd: UInt32?
    var incomingHex: UInt32?

    init(outgoingHex: UInt32? = nil,
         incomingHex: UInt32? = nil,
         outgoingHexEnd: UInt32? = nil) {
        self.outgoingHex = outgoingHex
        self.outgoingHexEnd = outgoingHexEnd
        self.incomingHex = incomingHex
    }

    static let theme = NXBubbleStyle()

    var hasOverrides: Bool {
        outgoingHex != nil || outgoingHexEnd != nil || incomingHex != nil
    }

    var hasOutgoingGradient: Bool {
        guard let start = outgoingHex, let end = outgoingHexEnd else { return false }
        return end != start
    }

    /// Цвета, на которых проверяется контраст текста: один для плоской
    /// заливки, пять точек для градиента (оба конца и середина). Проверять
    /// только середину значило бы проглядеть край, где текст исчезнет.
    private var outgoingTextSamples: [UInt32] {
        guard let start = outgoingHex else { return [] }
        guard let end = outgoingHexEnd, end != start else { return [start] }
        return (0...4).map { NXColorMath.mix(start, end, Double($0) / 4) }
    }

    /// Цвет текста, дающий лучший контраст в худшей точке заливки. Для
    /// произвольных цветов из ColorPicker «дизайнерский» порог темы не
    /// годится: выбираем строго по контрасту.
    private var outgoingTextHex: UInt32? {
        let samples = outgoingTextSamples
        guard !samples.isEmpty else { return nil }
        let dark: UInt32 = 0x0C0E13
        let white: UInt32 = 0xFFFFFF
        func worstContrast(_ text: UInt32) -> Double {
            samples.map { NXColorMath.contrastRatio($0, text) }.min() ?? 0
        }
        return worstContrast(dark) >= worstContrast(white) ? dark : white
    }

    /// Текст исходящего пузыря. При своём цвете читаемость считается по
    /// яркости заливки: белый текст на светлом пузыре был бы невидим, а
    /// тёмный на индиго — нечитаем.
    var outgoingText: Color {
        guard let hex = outgoingTextHex else { return NXColor.bubbleOutText }
        return Color(hex: hex)
    }

    /// Время и подписи внутри исходящего пузыря.
    var outgoingMeta: Color {
        outgoingHex == nil ? NXColor.bubbleOutMeta : outgoingText.opacity(0.72)
    }

    /// Галочка «прочитано» при своём цвете: акцент темы на произвольной
    /// заливке может оказаться нечитаемым.
    var outgoingStatus: Color {
        outgoingHex == nil ? NXColor.accentSolid : outgoingText
    }

    /// Текст входящего пузыря. Входящие никогда не используют цвет
    /// исходящих — только собственный цвет или токены темы.
    var incomingText: Color {
        guard let incomingHex else { return NXColor.text }
        return Color(hex: NXColorMath.readableTextStrict(on: incomingHex))
    }

    var incomingMeta: Color {
        incomingHex == nil ? NXColor.textSecondary : incomingText.opacity(0.72)
    }

    var incomingTertiary: Color {
        incomingHex == nil ? NXColor.textTertiary : incomingText.opacity(0.56)
    }

    /// Акцентная подпись (автор цитаты, «Переслано») во входящем пузыре.
    var incomingAccent: Color {
        incomingHex == nil ? NXColor.accent : incomingText.opacity(0.92)
    }

    /// Контраст текста на выбранной заливке. nil — заливка темы: там контраст
    /// уже посчитан темой, и пересчитывать его в редакторе нечего.
    var outgoingContrast: Double? {
        guard let hex = outgoingTextHex else { return nil }
        return outgoingTextSamples.map { NXColorMath.contrastRatio($0, hex) }.min()
    }

    var incomingContrast: Double? {
        guard let hex = incomingHex else { return nil }
        return NXColorMath.contrastRatio(hex, NXColorMath.readableTextStrict(on: hex))
    }

    /// Заливка пузыря. Для своего цвета — ровно выбранный цвет (или градиент
    /// из двух выбранных), без стекла и прозрачности: текст должен читаться
    /// на том цвете, который человек выбрал.
    var outgoingFill: AnyShapeStyle {
        if let outgoingHex {
            if let end = outgoingHexEnd, end != outgoingHex {
                return AnyShapeStyle(LinearGradient(colors: [Color(hex: outgoingHex),
                                                             Color(hex: end)],
                                                    startPoint: .topLeading,
                                                    endPoint: .bottomTrailing))
            }
            return AnyShapeStyle(Color(hex: outgoingHex))
        }
        if NXColor.bubbleGradient {
            return AnyShapeStyle(LinearGradient(colors: [NXColor.bubbleOut, NXColor.bubbleOutEnd],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing))
        }
        return AnyShapeStyle(NXColor.bubbleOut)
    }

    var incomingFill: AnyShapeStyle {
        if let incomingHex { return AnyShapeStyle(Color(hex: incomingHex)) }
        return AnyShapeStyle(NXColor.bubbleIn)
    }
}

private struct NXBubbleStyleKey: EnvironmentKey {
    static let defaultValue = NXBubbleStyle.theme
}

extension EnvironmentValues {
    /// Цвета пузырей текущего чата. Диалог выставляет их из оформления
    /// переписки; остальные экраны остаются на цветах темы.
    var nxBubbleStyle: NXBubbleStyle {
        get { self[NXBubbleStyleKey.self] }
        set { self[NXBubbleStyleKey.self] = newValue }
    }
}

struct BubbleBackground: View {
    var isOutgoing: Bool
    var isFirstInGroup: Bool
    var isLastInGroup: Bool
    /// Индивидуальные цвета чата из оформления переписки. nil — цвета темы,
    /// то есть прежнее поведение без изменений.
    var outgoingHex: UInt32? = nil
    var incomingHex: UInt32? = nil
    /// Второй цвет градиента исходящих: задан только если человек выбрал
    /// градиент в оформлении конкретного чата.
    var outgoingHexEnd: UInt32? = nil

    var body: some View {
        let big = NXMetric.bubbleRadius
        let small: CGFloat = 6
        let tl = (!isOutgoing && !isFirstInGroup) ? small : big
        let tr = (isOutgoing && !isFirstInGroup) ? small : big
        let bl = (!isOutgoing && !isLastInGroup) ? small : big
        let br = (isOutgoing && !isLastInGroup) ? small : big
        let shape = NXBubbleShape(topLeft: tl, topRight: tr, bottomLeft: bl, bottomRight: br)

        ZStack {
            if isOutgoing {
                if let outgoingHex {
                    if let end = outgoingHexEnd, end != outgoingHex {
                        shape.fill(LinearGradient(colors: [Color(hex: outgoingHex),
                                                           Color(hex: end)],
                                                  startPoint: .topLeading,
                                                  endPoint: .bottomTrailing))
                    } else {
                        shape.fill(Color(hex: outgoingHex))
                    }
                } else if NXColor.bubbleGradient {
                    shape.fill(LinearGradient(colors: [NXColor.bubbleOut, NXColor.bubbleOutEnd],
                                              startPoint: .topLeading,
                                              endPoint: .bottomTrailing))
                } else {
                    shape.fill(NXColor.bubbleOut)
                }
            } else if let incomingHex {
                // Входящий пузырь с собственным цветом: заливка ровно та,
                // что выбрана, — без стекла и прозрачности, иначе расчёт
                // контраста текста был бы неверным.
                shape.fill(Color(hex: incomingHex))
            } else if NXColor.bubbleGlass {
                shape.fill(.ultraThinMaterial)
                shape.fill(NXColor.bubbleIn.opacity(NXColor.bubbleOpacity * 0.42))
            } else {
                shape.fill(NXColor.bubbleIn.opacity(NXColor.bubbleOpacity))
            }
        }
        .overlay {
            if !isOutgoing {
                shape.stroke(incomingBorderColor, lineWidth: 1)
            }
        }
        .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: shadowY)
    }

    /// Рамка входящего пузыря: при своём цвете она выводится из читаемого
    /// текста, чтобы не исчезнуть на тёмной или светлой заливке.
    private var incomingBorderColor: Color {
        guard let incomingHex else {
            return NXColor.bubbleGlass ? Color.white.opacity(0.22) : NXColor.hairline
        }
        return Color(hex: NXColorMath.readableTextStrict(on: incomingHex)).opacity(0.12)
    }

    private var shadowColor: Color {
        if isOutgoing {
            if let outgoingHex { return Color(hex: outgoingHex).opacity(0.18) }
            return NXColor.bubbleOut.opacity(NXColor.bubbleGradient ? 0.18 : 0)
        }
        return NXColor.bubbleShadow
    }

    private var shadowRadius: CGFloat {
        if isOutgoing {
            return (outgoingHex != nil || NXColor.bubbleGradient) ? 7 : 1
        }
        return 1
    }

    private var shadowY: CGFloat {
        if isOutgoing {
            return (outgoingHex != nil || NXColor.bubbleGradient) ? 3 : 1
        }
        return 1
    }
}

// MARK: - Аватар

/// Относительные пути медиа превращаются в абсолютные здесь, а не в каждом
/// экране: сервер отдаёт `/v1/feed/media/<id>` и не знает, с какого хоста его
/// открыли.
enum NXMediaURL {
    static func resolve(_ path: String?) -> URL? {
        guard let path, !path.isEmpty, let base = URL(string: BuildStamp.apiURL) else { return nil }
        return URL(string: path, relativeTo: base)?.absoluteURL
    }
}

/// Аватары листаются чаще любого другого изображения: один и тот же человек
/// появляется в списке чатов, в шапке и в ленте. NSCache держит декодированные
/// картинки в памяти, а URLCache — байты на диске, поэтому повторный заход в
/// чат не мигает серым кругом.
final class AvatarImageCache {
    static let shared = AvatarImageCache()

    private let cache = NSCache<NSString, UIImage>()
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 16 << 20, diskCapacity: 64 << 20)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    private init() {
        cache.countLimit = 300
    }

    func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url.absoluteString as NSString)
    }

    func image(for url: URL) async -> UIImage? {
        if let hit = cached(url) { return hit }
        guard let (data, _) = try? await session.data(from: url),
              let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: url.absoluteString as NSString)
        return image
    }

    func store(_ image: UIImage, for url: URL) {
        cache.setObject(image, forKey: url.absoluteString as NSString)
    }
}

struct AvatarView: View {
    let name: String
    var size: CGFloat = NXMetric.avatar
    var online: Bool = false
    /// Относительный путь с сервера. nil — фото нет, показываем инициалы.
    var url: String? = nil

    @State private var photo: UIImage?

    private var remoteURL: URL? { NXMediaURL.resolve(url) }

    private var initials: String {
        let letters = name.split(separator: " ")
            .prefix(2)
            .compactMap { $0.first }
            .map(String.init)
            .joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    private static let palettes: [[UInt32]] = [
        [0xE8A87C, 0xD97757], [0x8FA6E8, 0x5B6BD6], [0x6FCF97, 0x2E9E6B],
        [0xB79BEA, 0x8B5CF6], [0x76D6E8, 0x3B82F6], [0xE8C56F, 0xD99E2B],
        [0x9AA7B8, 0x64748B], [0xE88FA5, 0xC94B6B]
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
            Group {
                if let photo {
                    Image(uiImage: photo)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(Circle())
                        .overlay { Circle().stroke(Color.white.opacity(0.18), lineWidth: 1) }
                } else {
                    Circle()
                        .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: size, height: size)
                        .overlay {
                            Text(initials)
                                .font(.system(size: size * 0.35, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .overlay { Circle().stroke(Color.white.opacity(0.18), lineWidth: 1) }
                }
            }
            .task(id: remoteURL) {
                guard let remoteURL else {
                    photo = nil
                    return
                }
                if let cached = AvatarImageCache.shared.cached(remoteURL) {
                    photo = cached
                    return
                }
                photo = await AvatarImageCache.shared.image(for: remoteURL)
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
                    .stroke(NXColor.hairline, lineWidth: 1)
            }
    }
}

struct NXSectionHeader: View {
    let title: String

    var body: some View {
        Text(title.uppercased())
            .font(NXFont.sectionTitle)
            .tracking(0.7)
            .foregroundStyle(NXColor.textTertiary)
            .padding(.horizontal, 4)
            .padding(.bottom, 1)
    }
}

struct NXIconTile: View {
    let systemName: String
    var tint: Color = NXColor.accent
    var size: CGFloat = 32

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.47, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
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
                NXIconTile(systemName: icon, tint: destructive ? NXColor.danger : tint, size: 32)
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
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)
            trailing

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(NXColor.textTertiary.opacity(0.8))
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: NXMetric.rowHeight)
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
            .fill(NXColor.hairline)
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

    @FocusState private var focused: Bool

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
            .focused($focused)
            .padding(.horizontal, 15)
            .frame(height: NXMetric.fieldHeight)
            .background(NXColor.field, in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
                    .stroke(focused ? NXColor.accent.opacity(0.55) : NXColor.hairline,
                            lineWidth: focused ? 1.5 : 1)
            }
            .animation(NXMotion.enabled(NXMotion.quick), value: focused)
        }
    }
}

struct NXSearchField: View {
    @Binding var text: String
    var placeholder: String = "Поиск"

    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(focused ? NXColor.accent : NXColor.textTertiary)

            TextField(placeholder, text: $text)
                .font(NXFont.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(NXColor.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(NXColor.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(focused ? NXColor.accent.opacity(0.45) : .clear, lineWidth: 1.5)
        }
        .animation(NXMotion.enabled(NXMotion.quick), value: focused)
    }
}

// MARK: - Кнопки

struct NXPrimaryButtonStyle: ButtonStyle {
    var enabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(NXFont.button)
            .foregroundStyle(NXColor.accentText)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(
                NXColor.accentSolid.opacity(enabled ? (configuration.isPressed ? 0.88 : 1) : 0.32),
                in: RoundedRectangle(cornerRadius: 15, style: .continuous)
            )
            .shadow(color: NXColor.accent.opacity(enabled ? 0.22 : 0), radius: 14, x: 0, y: 7)
            .scaleEffect(configuration.isPressed ? 0.988 : 1)
            .animation(NXMotion.enabled(NXMotion.quick), value: configuration.isPressed)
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
                NXColor.card.opacity(configuration.isPressed ? 0.72 : 1),
                in: RoundedRectangle(cornerRadius: 15, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .stroke(NXColor.hairline, lineWidth: 1)
            }
            .scaleEffect(configuration.isPressed ? 0.988 : 1)
            .animation(NXMotion.enabled(NXMotion.quick), value: configuration.isPressed)
    }
}

/// Компактная стеклянная кнопка для тулбаров.
struct NXGlassButton: View {
    let systemName: String
    var tint: Color = NXColor.text
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
                .overlay { Circle().stroke(NXColor.hairline, lineWidth: 1) }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Бейджи и состояния

/// Галочка подтверждённого аккаунта: синий круг с белой птичкой.
///
/// Геометрия задана в долях диаметра, поэтому знак остаётся собой и в строке
/// списка (12 pt), и в профиле (19 pt). Птичка собрана из двух капсул: их
/// круглые концы дают ровно тот же силуэт, что и обводка с `round`-концами,
/// но не требуют `Path.stroke`, который на Android может лечь иначе. Цвет
/// фиксированный — см. `NXColor.verified`.
///
/// Клиент только рисует флаг с сервера: из имени, ника или аватара знак не
/// выводится никогда. Это не украшение, а утверждение, что личность проверена.
struct NXVerifiedBadge: View {
    var size: CGFloat = 12
    /// На цветной плашке (исходящий пузырь) синий круг сливается с фоном.
    /// Тонкое белое кольцо возвращает границу, не меняя смысл знака.
    var onAccent: Bool = false

    /// Диаметр для кегля текста: галочка чуть ниже высоты заглавной буквы.
    /// 15–16 pt → 12, 25 pt → 19, подпись 11 pt → 9.
    static func size(forText textSize: CGFloat) -> CGFloat {
        max(9, (textSize * 0.75).rounded())
    }

    // Точки птички в единичном квадрате. Центр силуэта — (0.507, 0.500):
    // знак не «съезжает» вправо, хотя длинное плечо уходит к верхнему углу.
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
                .fill(NXColor.verified)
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
        // В строке с текстом низ галочки садится чуть выше базовой линии:
        // иначе она визуально «висит» над именем.
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - size * 0.08 }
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

struct NXBadge: View {
    let count: Int

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(NXFont.badge)
            .foregroundStyle(NXColor.accentText)
            .padding(.horizontal, 6.5)
            .frame(minWidth: 21, minHeight: 21)
            .background(NXColor.accentSolid, in: Capsule())
    }
}

struct NXEmptyState: View {
    let icon: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 15) {
            ZStack {
                Circle()
                    .fill(NXColor.accentSoft)
                    .frame(width: 88, height: 88)
                Circle()
                    .stroke(NXColor.accent.opacity(0.14), lineWidth: 1)
                    .frame(width: 88, height: 88)
                Image(systemName: icon)
                    .font(.system(size: 31, weight: .light))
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
                    .frame(maxWidth: 300)
                    .lineSpacing(2.5)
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
        .background(NXColor.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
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
        VStack(spacing: 0) {
            ForEach(0..<7, id: \.self) { index in
                HStack(spacing: 13) {
                    Circle().fill(NXColor.field).frame(width: 50, height: 50)
                    VStack(alignment: .leading, spacing: 8) {
                        RoundedRectangle(cornerRadius: 4).fill(NXColor.field).frame(width: 120, height: 12)
                        RoundedRectangle(cornerRadius: 4).fill(NXColor.field.opacity(0.7)).frame(width: 190, height: 10)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(height: 72)

                if index < 6 {
                    Rectangle().fill(NXColor.hairline).frame(height: 0.6).padding(.leading, 79)
                }
            }
        }
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
        .padding(.horizontal, NXMetric.screenPadding)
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
        .shadow(color: monochrome ? .clear : Color(hex: 0x4F46E5).opacity(0.28),
                radius: size * 0.16, x: 0, y: size * 0.08)
    }
}
