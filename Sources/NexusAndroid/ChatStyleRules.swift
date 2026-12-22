import Foundation
import NexusCore

// Keep the pure color and date rules in sync with the iOS reference.
// scripts/android/check-chat-style.py checks the presets and sample results.
struct NXBubbleColorPreset: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let hex: UInt32
}

enum NXBubbleColors {
    static let outgoing: [NXBubbleColorPreset] = [
        .init(id: "indigo", title: "Индиго", hex: 0x4F46E5),
        .init(id: "ocean", title: "Океан", hex: 0x0B72CC),
        .init(id: "emerald", title: "Изумруд", hex: 0x0F8F66),
        .init(id: "plum", title: "Слива", hex: 0x6D4AE0),
        .init(id: "graphite", title: "Графит", hex: 0x3E4652),
        .init(id: "sand", title: "Песок", hex: 0xE8D9B5),
    ]

    static let incoming: [NXBubbleColorPreset] = [
        .init(id: "snow", title: "Снег", hex: 0xFFFFFF),
        .init(id: "steel", title: "Сталь", hex: 0xE7EDF6),
        .init(id: "warm", title: "Тёплый", hex: 0xF6EFE3),
        .init(id: "night", title: "Ночной", hex: 0x222833),
        .init(id: "deep", title: "Глубокий", hex: 0x18202C),
        .init(id: "sage", title: "Шалфей", hex: 0xE3EFE6),
    ]
}

enum NXBubbleContrast {
    static func outgoing(_ start: UInt32, end: UInt32?) -> (text: UInt32, ratio: Double) {
        let samples: [UInt32]
        if let end, end != start {
            samples = (0...4).map { NXColorMath.mix(start, end, Double($0) / 4) }
        } else {
            samples = [start]
        }
        let dark: UInt32 = 0x0C0E13
        let white: UInt32 = 0xFFFFFF
        let darkRatio = samples.map { NXColorMath.contrastRatio($0, dark) }.min() ?? 0
        let whiteRatio = samples.map { NXColorMath.contrastRatio($0, white) }.min() ?? 0
        return darkRatio >= whiteRatio ? (dark, darkRatio) : (white, whiteRatio)
    }
}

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
}

/// Neighbors count as a group only within a day and less than 5 minutes apart.
struct NXBubblePosition {
    let showsDay: Bool
    let first: Bool
    let last: Bool

    init(_ messages: [ChatMessage], index: Int, calendar: Calendar = .current) {
        let current = messages[index]
        let previous = index > 0 ? messages[index - 1] : nil
        let next = index + 1 < messages.count ? messages[index + 1] : nil
        self.init(current: current, previous: previous, next: next,
                  previousDate: previous?.createdAt, calendar: calendar)
    }

    init(current: ChatMessage, previous: ChatMessage?, next: ChatMessage?,
         previousDate: Date?, calendar: Calendar = .current) {
        showsDay = previousDate.map { !calendar.isDate($0, inSameDayAs: current.createdAt) } ?? true
        first = showsDay || previous?.senderId != current.senderId ||
            (previous.map { current.createdAt.timeIntervalSince($0.createdAt) >= 300 } ?? true)
        last = next.map {
            $0.senderId != current.senderId || $0.createdAt.timeIntervalSince(current.createdAt) >= 300 ||
                !calendar.isDate($0.createdAt, inSameDayAs: current.createdAt)
        } ?? true
    }
}
