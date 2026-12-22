//
//  Models.swift
//  NEXUS
//
//  UI-модели. Отделены от сетевых (APIChat / APIMessage), чтобы экран
//  не зависел от формы JSON и мог показывать кэш, черновики и статусы.
//

import Foundation

/// Одинаковые правила локального поиска на iOS и Android.
struct NXChatFilter: Equatable {
    let query: String
    let unreadOnly: Bool

    init(_ input: String, unreadOnly: Bool) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        query = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
        self.unreadOnly = unreadOnly
    }

    var searchesPeople: Bool { !unreadOnly && query.count >= 3 }

    func matches(title: String, username: String?, unread: Int) -> Bool {
        guard !unreadOnly || unread > 0 else { return false }
        return query.isEmpty || title.localizedCaseInsensitiveContains(query)
            || (username?.localizedCaseInsensitiveContains(query) ?? false)
    }
}

/// Одинаковый цвет инициалов на обоих клиентах, независимо от запуска.
enum NXAvatarPalette {
    private static let pairs: [(UInt32, UInt32)] = [
        (0xF98954, 0xD64358), (0x748BFF, 0x4750C9), (0x25BF98, 0x057D74),
        (0xAB79FF, 0x7342CA), (0x42B9F6, 0x2962D8), (0xEDAA37, 0xD76422),
        (0x738FAE, 0x425D86), (0xF56FA2, 0xC73272)
    ]

    static func colors(for name: String) -> (UInt32, UInt32) {
        var hash = 0
        for scalar in name.unicodeScalars {
            hash = (hash &* 31 &+ Int(scalar.value)) & 0x7FFF_FFFF
        }
        return pairs[hash % pairs.count]
    }
}

enum MessageStatus: String, Codable {
    case sending
    case sent
    case failed
}

struct ChatMessage: Identifiable, Codable, Equatable {
    var id: String
    var chatId: String
    var seq: Int64
    var senderId: String
    var text: String
    var createdAt: Date
    var status: MessageStatus
    /// Вложение. Текст рядом — подпись, а не отдельное сообщение.
    var media: NXMedia? = nil
    /// 0…1, пока файл едет на сервер. nil у обычных сообщений.
    var uploadProgress: Double? = nil
    /// Заполнено только для сообщений официального канала NEXUS. Такие
    /// сообщения не шифруются MLS: их пишет сервер, и карточка говорит об этом
    /// прямо, а не притворяется расшифрованным текстом.
    var system: SystemCard? = nil
    /// id сообщения, на которое это отвечает. Опционально, чтобы старый кэш
    /// на устройстве продолжал читаться после обновления приложения.
    var replyTo: String? = nil
    var editedAt: Date? = nil
    var deletedAt: Date? = nil
    /// Реакции приходят с сервера и обновляются событиями. nil у старых
    /// записей кэша.
    var reactions: [APIReaction]? = nil
    /// Подпись «Переслано от …» лежит внутри шифротекста, сервер её не видит.
    var forwardedFrom: String? = nil
    /// Галочка источника на момент пересылки. nil у старых сообщений и у
    /// источников без подтверждения.
    var forwardedVerified: Bool? = nil
    /// Набор стикера из MLS-payload: нужен, чтобы по тапу открыть окно набора
    /// и предложить сохранить его. nil у старых сообщений и у стикеров,
    /// отправленных до появления синхронизации наборов.
    var stickerPack: NXStickerPackRef? = nil

    var isPending: Bool { status == .sending }
    var isDeleted: Bool { deletedAt != nil }
    var isSticker: Bool { media?.kind == .sticker }
    var chips: [APIReaction] { reactions ?? [] }

    /// Строка для списка чатов: подпись, если она есть, иначе тип вложения.
    var previewText: String {
        if isDeleted { return "Сообщение удалено" }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let media { return media.kind.title }
        return ""
    }
}

// MARK: - Официальный канал

/// The fixed id of the official account (`internal/mvp/system.go`). A card is
/// not a card because of its `type` alone: an envelope that claims
/// `system_event` but was sent by anybody else must not borrow the official
/// voice.
enum NXSystemIdentity {
    static let userID = "00000000000000000000000000"
}

/// The digits a code field accepts. Paste, autofill and Backspace all pass
/// through here, so `"Ваш код: 482 915"` becomes six digits, a seventh digit
/// is ignored, and a letter is dropped instead of becoming part of the code.
enum OTPCode {
    static func normalize(_ raw: String, length: Int = 6) -> String {
        var value = String(raw.filter { $0.isASCII && $0.isNumber })
        if value.count > length {
            value = String(value.prefix(length))
        }
        return value
    }
}

struct SystemCardField: Codable, Equatable, Identifiable {
    var id: String { label + "\u{0}" + value }
    let label: String
    let value: String
}

struct SystemCardAction: Codable, Equatable {
    let type: String
    let label: String
    let url: String?
}

struct SystemCard: Codable, Equatable {
    let eventId: String?
    let kind: String
    let title: String
    let body: String
    let fields: [SystemCardField]?
    let action: SystemCardAction?
    let createdAt: String?

    // Сервер пишет event_id и created_at. Без этих ключей оба поля молча
    // декодировались бы в nil — карточка рисовалась бы, но теряла ссылку на
    // событие, которым её можно сверить с очередью доставки.
    enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
        case kind, title, body, fields, action
        case createdAt = "created_at"
    }

    var linkURL: URL? {
        guard action?.type == "link", let raw = action?.url else { return nil }
        return URL(string: raw)
    }
}

extension APIMessage {
    /// Карточка события, если это сообщение официального канала. Полезная
    /// нагрузка — обычный JSON: сервер уже подписал её своим происхождением.
    ///
    /// Проверяются два признака, а не один: тип и автор. Тип `system_event`
    /// может прийти только от серверного аккаунта — API не принимает такой
    /// конверт от человека, — но клиент не должен полагаться на это молча:
    /// чужая карточка с тем же типом остаётся обычным сообщением.
    var systemCard: SystemCard? {
        guard type == "system_event", senderId == NXSystemIdentity.userID else { return nil }
        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        return try? JSONDecoder().decode(SystemCard.self, from: data)
    }
}

struct ChatItem: Identifiable, Equatable {
    var id: String
    var title: String
    var preview: String
    var date: Date?
    var unread: Int
    var peerId: String?
    var peerUsername: String?
    var peerAvatar: String?
    /// Личные настройки списка: закреплён и заглушён.
    var pinned: Bool = false
    var muted: Bool = false
    /// Чат с официальным NEXUS: рисуется с галочкой и без композера.
    var official: Bool = false
    /// Подтверждённый аккаунт собеседника. Сервер отдаёт флаг в `peer`;
    /// список чатов его только показывает, вывести галочку из имени нельзя.
    var verified: Bool = false
}

/// One MLS leaf. `identity` is the device id the leaf was created from, which
/// is what lets a client turn "remove this person" into "remove these leaves".
struct MLSMember: Equatable {
    let leafIndex: UInt32
    let identity: String
}

/// Result of `nexus_add_member`: the commit goes to existing members, the
/// welcome only to the device being added. They are different MLS messages
/// with different audiences and must never be treated as interchangeable.
struct MemberAddition {
    let commit: Data
    let welcome: Data
}

extension APIChat {
    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        if let peer { return peer.displayName.isEmpty ? "@\(peer.username)" : peer.displayName }
        return "Диалог"
    }

    /// Официальный канал NEXUS. Флаг ставит сервер; тип проверяется как
    /// страховка — кэш, записанный до появления флага, всё равно должен
    /// открываться правильным экраном. Выводить это из имени собеседника
    /// нельзя: имя может взять кто угодно, флаг — нет.
    var isOfficial: Bool { official == true || type == "system" }

    // Only the server-owned notifications chat is exempt from the channel filter.
    var isInboxChat: Bool {
        type == "system" || (!isOfficial && type != "channel")
    }
}

enum NXInbox {
    /// Keep server order within each section. Saved Messages is always present
    /// but must never displace a pinned conversation when it is unpinned.
    static func ordered<T>(_ rows: [T], pinned: (T) -> Bool, saved: (T) -> Bool) -> [T] {
        var pins: [T] = [], notes: [T] = [], regular: [T] = []
        for row in rows {
            if pinned(row) { pins.append(row) }
            else if saved(row) { notes.append(row) }
            else { regular.append(row) }
        }
        return pins + notes + regular
    }
}

/// Согласование существительного с числом: 1 диалог, 2 диалога, 5 диалогов,
/// 11 диалогов, 21 диалог. В русском три формы, и «1 диалогов» читается как
/// ошибка иностранца — а увидеть её теперь мог каждый новый аккаунт, потому
/// что официальный канал есть у всех с момента регистрации.
enum RussianPlural {
    static func of(_ count: Int, _ one: String, _ few: String, _ many: String) -> String {
        let n = abs(count)
        // 11–14 — исключение: «одиннадцать диалогов», а не «диалог».
        if (11...14).contains(n % 100) { return many }
        switch n % 10 {
        case 1: return one
        case 2...4: return few
        default: return many
        }
    }
}

enum DateParsing {
    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func date(from string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        if let parsed = iso.date(from: string) ?? isoPlain.date(from: string) {
            return parsed
        }
        // Go сериализует time.Time как RFC3339Nano: шесть знаков после точки,
        // а ISO8601DateFormatter ждёт миллисекунды. Обрезаем дробь и пробуем
        // снова — иначе время сообщения молча превращается в «сейчас».
        guard let normalized = trimmedFraction(string) else { return nil }
        return iso.date(from: normalized) ?? isoPlain.date(from: normalized)
    }

    private static func trimmedFraction(_ string: String) -> String? {
        guard let dot = string.firstIndex(of: ".") else { return nil }
        var end = string.index(after: dot)
        while end < string.endIndex, string[end].isNumber {
            end = string.index(after: end)
        }
        let fraction = string[string.index(after: dot)..<end]
        guard fraction.count > 3 else { return nil }
        let keepEnd = string.index(dot, offsetBy: 4)
        return String(string[..<keepEnd]) + String(string[end...])
    }
}

// MARK: - Присутствие

/// Подтверждённое присутствие собеседника. Собирается только из ответа
/// `GET /v1/users/{id}/presence` или события WebSocket; клиент не выводит
/// «в сети» из активности локальной переписки и не пишет присутствие в кэш.
struct NXPresence: Equatable, Sendable {
    let online: Bool
    let lastSeenAt: Date?
    /// Огрублённое время визита (`сегодня`, `недавно`), если точное сервер
    /// скрыл настройками приватности.
    let coarse: String?
    /// Когда сервер перестаёт подтверждать статус. nil — событие без срока,
    /// оно действует до следующего события или конца сессии.
    let expiresAt: Date?
    let receivedAt: Date

    /// Онлайн живёт ровно столько, сколько сервер его подтвердил. Истёкший
    /// срок — это «статус неизвестен», поэтому индикатор просто исчезает.
    func isOnlineNow(_ now: Date = Date()) -> Bool {
        guard online else { return false }
        guard let expiresAt else { return true }
        return expiresAt > now
    }

    /// «был(а) в 14:32», «был(а) вчера в 14:32», «был(а) недавно».
    /// nil — сервер не разрешил показывать время: тогда под именем остаётся
    /// строка про шифрование, а не выдуманное «был(а) давно».
    var lastSeenLabel: String? {
        if let lastSeenAt {
            return "был(а) " + Self.stamp(for: lastSeenAt)
        }
        guard let coarse else { return nil }
        switch coarse.lowercased() {
        case "recently", "just_now", "just-now":
            return "был(а) недавно"
        case "today":
            return "был(а) сегодня"
        case "yesterday":
            return "был(а) вчера"
        case "this_week", "this-week", "week":
            return "был(а) на этой неделе"
        case "this_month", "this-month", "month":
            return "был(а) в этом месяце"
        case "long_ago", "long-ago":
            return "был(а) давно"
        default:
            // Неизвестный токен сервера не переводим наугад: это был бы
            // придуманный факт, а не данные с сервера.
            return nil
        }
    }

    private static func stamp(for date: Date) -> String {
        let calendar = Calendar.current
        let time = formatted(date, "HH:mm")
        if calendar.isDateInToday(date) { return "в \(time)" }
        if calendar.isDateInYesterday(date) { return "вчера в \(time)" }
        if calendar.isDate(date, equalTo: Date(), toGranularity: .year) {
            return "\(formatted(date, "d MMMM")) в \(time)"
        }
        return formatted(date, "d MMMM yyyy")
    }

    /// Форматтер создаётся на вызов, а не лежит в статической переменной:
    /// DateFormatter не Sendable, и общий статический экземпляр в Swift 6
    /// стал бы гонкой. Форматирование подписи в шапке стоит микросекунды.
    private static func formatted(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}

/// Кто сейчас печатает в чате. Запись снимается по expires_at (или примерно
/// через шесть секунд, если сервер не прислал срок), поэтому «печатает…» не
/// может залипнуть навсегда.
struct NXTyping: Equatable, Sendable {
    let userID: String
    /// true — собеседник записывает голосовое, false — набирает текст.
    let voice: Bool
    /// Что именно делает собеседник: «text», «voice» или «photo». Сервер
    /// различает эти виды, и подпись в шапке не должна называть отправку
    /// фото набором текста.
    var kind: String = "text"
    let expiresAt: Date

    var label: String {
        switch kind.lowercased() {
        case "voice", "voice_note": return "записывает голосовое…"
        case "photo": return "отправляет фото…"
        default: return "печатает…"
        }
    }
}
