//
//  API.swift
//  NEXUS
//
//  HTTP-клиент. Формы ответов выверены по internal/mvp (Go), а не по догадкам:
//  сообщение приходит как message_id, история — как {messages, has_more}.
//

import Foundation
// On Linux and Android, URLSession lives in a separate module. Apple platforms
// do not have it, so the import is conditional rather than unconditional.
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - DTO

struct TokenPair: Codable {
    let accessToken: String
    let refreshToken: String
    let accessExpiresAt: String
    let refreshExpiresAt: String
    let sessionId: String

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case accessExpiresAt = "access_expires_at"
        case refreshExpiresAt = "refresh_expires_at"
        case sessionId = "session_id"
    }
}

/// Оформление, которое следует за аккаунтом. Сервер хранит его как
/// непрозрачный JSON: клиент сам решает, что такое тема.
struct AppearancePayload: Codable, Equatable {
    var themeID: String
    var customTheme: NXTheme?
    var defaultBackground: String

    enum CodingKeys: String, CodingKey {
        case themeID = "theme_id"
        case customTheme = "custom_theme"
        case defaultBackground = "default_background"
    }
}

struct APIAppearance: Codable {
    let appearance: AppearancePayload?
}

struct APIUser: Codable, Identifiable, Hashable {
    let id: String
    let username: String
    let displayName: String
    let bio: String?
    /// Относительный путь к публичному медиа. nil — фото нет, рисуем инициалы.
    let avatarURL: String?
    /// Ставит сервер: true только у единственного официального аккаунта.
    /// По этому флагу клиент скрывает композер и рисует системный чат.
    let official: Bool?
    /// Галочка подтверждённого аккаунта. Приходит только когда true;
    /// отсутствие ключа означает «не подтверждён», а не «неизвестно».
    /// Значение по умолчанию держит memberwise init совместимым с вызовами,
    /// которые собирают автора из ленты и не знают про галочку.
    ///
    /// `var`, а не `let`, — это не стиль. Синтезированный `init(from:)`
    /// пропускает неизменяемое свойство с начальным значением (компилятор
    /// предупреждает: «immutable property will not be decoded»), поэтому
    /// `let verified: Bool? = nil` навсегда оставался nil: галочку видел
    /// только официальный аккаунт, у которого флаг зовётся `official`.
    /// У `var` значение по умолчанию действует лишь в memberwise init,
    /// а декодер его перезаписывает.
    var verified: Bool? = nil
    /// Относительно текущего пользователя: он заблокировал этого человека.
    let blocked: Bool?
    let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case id, username, bio, official, verified, blocked
        case displayName = "display_name"
        case avatarURL = "avatar_url"
        case createdAt = "created_at"
    }
}

struct APIDevice: Codable, Identifiable {
    let id: String
    let name: String
    let platform: String
    let trusted: Bool?
    let revokedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, name, platform, trusted
        case revokedAt = "revoked_at"
    }

    var isRevoked: Bool { revokedAt != nil }

    static func revocationMessage(userId: String, deviceId: String, issuedAt: String) -> String {
        ["nexus-revoke-v1", userId, deviceId, issuedAt].joined(separator: "|")
    }
}

/// Ответ `GET /v1/users/{id}/presence`. Все поля необязательны: приватность
/// может скрыть и статус, и время последнего визита. nil — это «неизвестно»,
/// а не «офлайн»: клиент не имеет права дорисовывать «в сети» из отсутствия
/// данных и не должен считать скрытое присутствие офлайном.
struct APIPresence: Decodable {
    let status: String?
    let online: Bool?
    let lastSeenAt: String?
    /// Огрублённое время визита (сервер: recently/today/week/long_ago), когда
    /// точное скрыто настройками приватности.
    let coarse: String?
    let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case status, online, coarse, state, presence
        case lastSeenAt = "last_seen_at"
        case lastSeenCoarse = "last_seen_coarse"
        case lastSeen = "last_seen"
        case expiresAt = "expires_at"
    }

    init(from decoder: Decoder) throws {
        // Сервер может ответить и голым объектом, и обёрткой {"presence": …}.
        // Оба вида встречаются в API (`appearance` устроен так же), поэтому
        // разбираем оба, а не падаем на одном из них.
        let root = try decoder.container(keyedBy: CodingKeys.self)
        let c: KeyedDecodingContainer<CodingKeys>
        if root.contains(.presence) {
            c = try root.nestedContainer(keyedBy: CodingKeys.self, forKey: .presence)
        } else {
            c = root
        }
        online = try c.decodeIfPresent(Bool.self, forKey: .online)
        // PROTOCOL.md называет поле `state`; текущий контракт — `status`.
        let rawStatus = try c.decodeIfPresent(String.self, forKey: .status)
        let rawState = try c.decodeIfPresent(String.self, forKey: .state)
        status = rawStatus ?? rawState
        let rawLastSeen = try c.decodeIfPresent(String.self, forKey: .lastSeenAt)
        let rawLastSeenLegacy = try c.decodeIfPresent(String.self, forKey: .lastSeen)
        lastSeenAt = rawLastSeen ?? rawLastSeenLegacy
        // Текущий сервер отдаёт огрублённое время как last_seen_coarse;
        // `coarse` оставлен как переносимый алиас для других платформ.
        let rawCoarse = try c.decodeIfPresent(String.self, forKey: .lastSeenCoarse)
        let rawCoarseAlias = try c.decodeIfPresent(String.self, forKey: .coarse)
        coarse = rawCoarse ?? rawCoarseAlias
        expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
    }
}

/// Настройки приватности присутствия: GET/PUT `/v1/privacy/presence`.
///
/// `privacy` — режим по умолчанию: all / contacts / nobody. `allow` и
/// `never` — списки account id, которые перебивают режим: «always» показывает
/// точное время визита даже при `contacts`/`nobody`, «never» принудительно
/// скрывает его даже при `all`. Сервер применяет это сам, поэтому клиент не
/// может «спрятать» статус только у себя — он обязан сохранить настройку.
struct APIPresencePrivacy: Codable, Equatable, Sendable {
    var privacy: String
    var allow: [String]
    var never: [String]

    mutating func setException(_ id: String, allowed: Bool?) {
        allow.removeAll { $0 == id }
        never.removeAll { $0 == id }
        guard let allowed else { return }
        if allowed { allow.append(id) } else { never.append(id) }
    }

    init(privacy: String = "all", allow: [String] = [], never: [String] = []) {
        self.privacy = privacy
        self.allow = allow
        self.never = never
    }
}

struct DevicePayload: Codable {
    let deviceId: String
    let publicKey: String
    let certificate: String
    let issuedAt: String
    let platform: String
    let name: String

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case publicKey = "public_key"
        case certificate
        case issuedAt = "issued_at"
        case platform, name
    }
}

struct LoginResult: Codable {
    let user: APIUser
    let device: APIDevice
    let tokens: TokenPair
}

// MARK: - Email identity

struct APIRegistrationStart: Decodable {
    let intentId: String
    let emailMasked: String
    let expiresIn: Int
    let resendAfter: Int
    let delivery: String

    enum CodingKeys: String, CodingKey {
        case intentId = "intent_id"
        case emailMasked = "email_masked"
        case expiresIn = "expires_in"
        case resendAfter = "resend_after"
        case delivery
    }
}

struct APIRegistrationResult: Decodable {
    let userId: String
    let username: String
    let emailMasked: String

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case username
        case emailMasked = "email_masked"
    }
}

struct APIRegistrationStatus: Decodable {
    let status: String
    let emailMasked: String
    let expiresIn: Int

    enum CodingKeys: String, CodingKey {
        case status
        case emailMasked = "email_masked"
        case expiresIn = "expires_in"
    }
}

struct APIEmailChangeStart: Decodable {
    let changeId: String
    let emailMasked: String
    let expiresIn: Int
    let resendAfter: Int
    let delivery: String

    enum CodingKeys: String, CodingKey {
        case changeId = "change_id"
        case emailMasked = "email_masked"
        case expiresIn = "expires_in"
        case resendAfter = "resend_after"
        case delivery
    }
}

struct APIEmailStatus: Decodable {
    let email: String
    let emailMasked: String
    let verified: Bool
    let verifiedAt: String?
    let pendingChange: APIEmailPending?

    struct APIEmailPending: Decodable {
        let changeId: String
        let emailMasked: String
        let expiresIn: Int

        enum CodingKeys: String, CodingKey {
            case changeId = "change_id"
            case emailMasked = "email_masked"
            case expiresIn = "expires_in"
        }
    }

    enum CodingKeys: String, CodingKey {
        case email
        case emailMasked = "email_masked"
        case verified
        case verifiedAt = "verified_at"
        case pendingChange = "pending_change"
    }
}

// MARK: - Доверие и модерация

/// Что сервер думает об аккаунте и какие лимиты из этого следуют. Уровни не
/// секретны: человек видит и причину, и числа, иначе «ограничение» выглядит
/// как поломка приложения.
struct APIRestrictions: Decodable {
    struct Limits: Decodable {
        let messagesPerMinute: Int
        let newChatsPerDay: Int
        let contactsPerDay: Int
        let reportsPerDay: Int

        enum CodingKeys: String, CodingKey {
            case messagesPerMinute = "messages_per_minute"
            case newChatsPerDay = "new_chats_per_day"
            case contactsPerDay = "contacts_per_day"
            case reportsPerDay = "reports_per_day"
        }
    }

    struct Appeal: Decodable {
        let id: String
        let status: String
        let createdAt: String

        enum CodingKeys: String, CodingKey {
            case id, status
            case createdAt = "created_at"
        }
    }

    let level: String
    let reason: String?
    let reasonCode: String?
    let limits: Limits
    let appealable: Bool
    let restrictedUntil: String?
    let appeal: Appeal?

    enum CodingKeys: String, CodingKey {
        case level, reason, limits, appealable, appeal
        case reasonCode = "reason_code"
        case restrictedUntil = "restricted_until"
    }
}

struct APIAppealReceipt: Decodable {
    let appealId: String
    let status: String

    enum CodingKeys: String, CodingKey {
        case appealId = "appeal_id"
        case status
    }
}

struct APIAttestation: Encodable {
    let platform: String
    let token: String
    let keyId: String
    let challenge: String

    enum CodingKeys: String, CodingKey {
        case platform, token, challenge
        case keyId = "key_id"
    }
}

struct APIAttestationChallenge: Decodable {
    let challenge: String
    let expiresIn: Int

    enum CodingKeys: String, CodingKey {
        case challenge
        case expiresIn = "expires_in"
    }
}

struct APIClientConfig: Decodable {
    struct Email: Decodable {
        let configured: Bool
        let provider: String
    }
    struct Captcha: Decodable {
        let enabled: Bool
    }
    struct Attestation: Decodable {
        let ios: Bool
        let android: Bool
    }
    let email: Email
    let captcha: Captcha
    let attestation: Attestation
}

struct RegistrationDevice: Encodable {
    let deviceId: String
    let platform: String
    let name: String
    let appVersion: String

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case platform, name
        case appVersion = "app_version"
    }
}

struct APIChat: Codable, Identifiable {
    let id: String
    let type: String
    let title: String?
    let peer: APIUser?
    let unreadCount: Int
    let lastSeq: Int64
    let lastMessage: APIMessage?
    let createdAt: String?
    /// Официальный канал NEXUS. Сервер выставляет флаг сам; клиент его только
    /// отображает и никогда не выводит из имени собеседника.
    let official: Bool?

    /// Личные настройки списка: закрепление и «не беспокоить».
    var pinned: Bool?
    var mutedUntil: String?

    /// Размер ростера и роль вызывающего. У диалога оба поля пустые.
    var memberCount: Int?
    var myRole: String?

    /// Подтверждения второй стороны. nil означает «подтверждения не было»,
    /// а не «прочитано всё»: рисовать вторую галочку без события нельзя.
    var peerReadSeq: Int64?
    var peerDeliveredSeq: Int64?

    /// Создатель чата (user id). Для личного диалога это инициатор: только он
    /// создаёт каноническую MLS-группу, остальные входят по его Welcome. Без
    /// этого поля (старый сервер) устройство не может отличить себя от
    /// создателя и работает по-прежнему — создаёт группу само.
    ///
    /// `var` с nil по умолчанию: декодер заполняет поле, когда ключ пришёл, а
    /// memberwise init (черновик личного чата) продолжает работать без него.
    var createdBy: String? = nil
    var saved: Bool? = nil
    var isSaved: Bool { saved == true }

    enum CodingKeys: String, CodingKey {
        case id, type, title, peer, official, pinned, saved
        case unreadCount = "unread_count"
        case lastSeq = "last_seq"
        case lastMessage = "last_message"
        case createdAt = "created_at"
        case mutedUntil = "muted_until"
        case peerReadSeq = "peer_read_seq"
        case peerDeliveredSeq = "peer_delivered_seq"
        case memberCount = "member_count"
        case myRole = "my_role"
        case createdBy = "created_by"
    }

    var isMuted: Bool {
        guard let mutedUntil, let date = DateParsing.date(from: mutedUntil) else { return false }
        return date > Date()
    }
}

struct APIMessage: Codable, Identifiable {
    let id: String
    let chatId: String
    let chatSeq: Int64
    let senderId: String
    let type: String
    let payload: [String: JSONValue]
    let createdAt: String
    let replyTo: String?
    /// Present on messages this device sent. It lets the client match a
    /// confirmed message to its pending bubble after a lost response instead of
    /// showing the same photo twice.
    let clientMsgId: String?
    let editedAt: String?
    let deletedAt: String?
    let reactions: [APIReaction]?

    enum CodingKeys: String, CodingKey {
        case id = "message_id"
        case chatId = "chat_id"
        case chatSeq = "chat_seq"
        case senderId = "sender_id"
        case type, payload, reactions
        case createdAt = "created_at"
        case replyTo = "reply_to"
        case clientMsgId = "client_msg_id"
        case editedAt = "edited_at"
        case deletedAt = "deleted_at"
    }
}

/// Один эмодзи на сообщении. `me` — сервер уже посчитал, ставил ли его
/// текущий пользователь, чтобы клиент не угадывал по списку участников.
struct APIReaction: Codable, Hashable {
    let emoji: String
    let count: Int
    let me: Bool
}

/// Участник группы. `deviceIds` — MLS-листья этого человека: без них нельзя
/// собрать commit на удаление, потому что лист адресуется устройством, а не
/// пользователем.
struct APIChatMember: Codable, Identifiable, Hashable {
    let userId: String
    let username: String
    let displayName: String
    let avatarURL: String?
    let role: String
    let joinedAt: String?
    let deviceIds: [String]?
    /// Галочка подтверждённого аккаунта. Необязательное поле: старые
    /// серверы его не присылают, и ростер должен остаться читаемым.
    let verified: Bool?

    var id: String { userId }
    var isOwner: Bool { role == "owner" }
    var canManage: Bool { role == "owner" || role == "admin" }
    var isVerified: Bool { verified ?? false }
    var title: String { displayName.isEmpty ? "@\(username)" : displayName }

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case username
        case displayName = "display_name"
        case avatarURL = "avatar_url"
        case role
        case joinedAt = "joined_at"
        case deviceIds = "device_ids"
        case verified
    }
}

struct ChatMemberPage: Codable {
    let data: [APIChatMember]
}

/// Ответ `GET /v1/system/chat`: идентификатор канала и подтверждённая
/// сервером личность его автора. Поле verified приходит с сервера, а не
/// выводится клиентом из имени.
struct APISystemChat: Codable {
    let chatId: String
    let userId: String
    let username: String
    let verified: Bool

    enum CodingKeys: String, CodingKey {
        case chatId = "chat_id"
        case userId = "user_id"
        case username, verified
    }
}

struct MessagesPage: Codable {
    let messages: [APIMessage]
    let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case messages
        case hasMore = "has_more"
    }
}

struct SendResult: Codable {
    let messageId: String
    let chatSeq: Int64
    let createdAt: String
    let duplicate: Bool?

    enum CodingKeys: String, CodingKey {
        case messageId = "message_id"
        case chatSeq = "chat_seq"
        case createdAt = "created_at"
        case duplicate
    }
}

// MARK: - Вложения

struct UploadInit: Codable {
    let uploadId: String
    let chunkSize: Int
    let totalChunks: Int

    enum CodingKeys: String, CodingKey {
        case uploadId = "upload_id"
        case chunkSize = "chunk_size"
        case totalChunks = "total_chunks"
    }
}

struct UploadState: Codable {
    let uploadId: String
    let status: String
    let size: Int64
    let chunkSize: Int
    let totalChunks: Int
    let receivedChunks: [Int]
    let mime: String
    let kind: String

    enum CodingKeys: String, CodingKey {
        case uploadId = "upload_id"
        case status, size, mime, kind
        case chunkSize = "chunk_size"
        case totalChunks = "total_chunks"
        case receivedChunks = "received_chunks"
    }
}

struct AttachmentReceipt: Codable {
    let attachmentId: String
    let size: Int64
    let sha256: String
    let mime: String
    let kind: String

    enum CodingKeys: String, CodingKey {
        case attachmentId = "attachment_id"
        case size, sha256, mime, kind
    }
}

struct KeyPackageResponse: Codable {
    let deviceId: String
    let keyPackage: String

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case keyPackage = "key_package"
    }
}

struct CiphertextPayload: Encodable {
    let ciphertextHex: String

    enum CodingKeys: String, CodingKey {
        case ciphertextHex = "ciphertext_hex"
    }
}

/// Первое сообщение в чате несёт и commit, и welcome: у получателя ещё нет
/// группы, ему нужен welcome, остальным — commit. Один тип `mls_commit`
/// проходит серверную валидацию без изменений бэкенда.
struct CommitPayload: Encodable {
    let commit: String
    let welcome: String
    /// True only when this commit creates a new MLS group for a direct chat
    /// (initial bootstrap or a reinstall/reset). The server allows either
    /// participant to send it; clients order such resets by chat_seq.
    let rekey: Bool?

    init(commit: String, welcome: String, rekey: Bool? = nil) {
        self.commit = commit
        self.welcome = welcome
        self.rekey = rekey
    }
}

extension APIMessage {
    /// Client marker on a direct-chat group-creation commit.
    var isDirectRekeyCommit: Bool {
        if case .bool(let value)? = payload["rekey"] { return value }
        return false
    }
}

enum JSONValue: Codable {
    case string(String), number(Double), object([String: JSONValue]), array([JSONValue]), bool(Bool), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .null }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }
}

struct APIError: Codable, Error, LocalizedError {
    let code: String
    let detail: String?

    var errorDescription: String? {
        switch code {
        case "invalid_request": return detail ?? "Проверьте введённые данные"
        case "profile_photos_full": return "В профиле уже 20 фотографий. Удалите одну, чтобы добавить новую."
        case "not_found": return "Не найдено"
        case "forbidden": return "Нет доступа"
        case "blocked": return "Пользователь заблокирован"
        case "no_keypackage": return "Устройство собеседника ещё не готово к шифрованию"
        case "refresh_failed": return "Сессия истекла, войдите заново"
        case "device_error", "invalid_certificate": return detail ?? "Ошибка устройства"
        case "invalid_credentials": return "Неверный username или ключ восстановления"
        case "too_many_attempts": return "Слишком много попыток. Попробуйте позже"
        case "busy": return "Сервер перегружен. Попробуйте ещё раз"
        case "no_escrow": return "Для этого аккаунта не настроено восстановление"
        case "recovery_required": return "Сервер требует ключ восстановления — обновите приложение"
        case "invalid_escrow": return detail ?? "Ключ аккаунта не удалось запечатать"
        case "invalid_username": return "Username занят или не подходит по формату"
        case "username_taken": return "Этот username уже занят"
        case "invalid_email": return "Проверьте адрес почты"
        case "email_required": return "Регистрация теперь требует подтверждения email — обновите приложение"
        case "email_unavailable": return "Отправка писем на сервере не настроена. Регистрация временно недоступна"
        case "email_delivery_failed": return "Не удалось отправить письмо. Проверьте адрес и попробуйте ещё раз"
        case "email_taken": return "У этого адреса уже есть аккаунт. Войдите в него"
        case "email_unchanged": return "Этот адрес уже привязан к аккаунту"
        case "invalid_code": return "Код не подошёл. Проверьте цифры"
        case "code_expired": return "Код истёк. Запросите новый"
        case "already_used": return "Этот код уже использован"
        case "invalid_intent": return "Регистрация не найдена. Начните заново"
        case "account_blocked": return "Аккаунт заблокирован. Откройте настройки ограничений"
        case "appeal_exists": return "Апелляция уже отправлена"
        case "captcha_failed", "captcha_required": return "Не удалось пройти проверку. Попробуйте ещё раз"
        case "attestation_failed": return "Проверка устройства не прошла. Попробуйте ещё раз"
        default:
            if let detail, !detail.isEmpty { return detail }
            return "Ошибка сети (\(code))"
        }
    }
}

// MARK: - Клиент

private struct Empty: Codable {}

private struct Envelope<P: Encodable>: Encodable {
    let clientMsgId: String
    let type: String
    let payload: P
    let replyTo: String?

    enum CodingKeys: String, CodingKey {
        case clientMsgId = "client_msg_id"
        case type, payload
        case replyTo = "reply_to"
    }
}

/// Raised when the refresh token is gone or rejected. AppSession turns this
/// into a clean sign-out instead of leaving the UI in a half-authenticated
/// state where every request fails with 401.
struct SessionExpiredError: LocalizedError {
    var errorDescription: String? { "Сессия истекла, войдите заново" }
}

actor APIClient {
    private let baseURL: URL
    private let urlSession: URLSession

    private var token: String?
    private var deviceId: String?
    private var refreshToken: String?
    private var onTokensRefreshed: (@Sendable (TokenPair) -> Void)?
    private var onSessionExpired: (@Sendable () -> Void)?
    /// Single-flight guard: concurrent requests that hit 401 share one refresh
    /// instead of racing each other and invalidating the rotated token.
    private var refreshTask: Task<TokenPair, Error>?

    init(baseURL: URL) {
        self.baseURL = baseURL
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.timeoutIntervalForRequest = 20
        // swift-corelibs-foundation (Linux, Android) exposes this read-only.
        // The behaviour it turns off is the same either way: a request that
        // cannot connect fails after the timeout instead of waiting forever.
        #if !canImport(FoundationNetworking)
        cfg.waitsForConnectivity = false
        #endif
        self.urlSession = URLSession(configuration: cfg)
    }

    // MARK: конфигурация

    func setCredentials(accessToken: String, deviceId: String) {
        self.token = accessToken
        self.deviceId = deviceId
    }

    func setRefreshToken(_ value: String?) {
        self.refreshToken = value
    }

    func setRefreshHandler(_ handler: (@Sendable (TokenPair) -> Void)?) {
        self.onTokensRefreshed = handler
    }

    func setSessionExpiredHandler(_ handler: (@Sendable () -> Void)?) {
        self.onSessionExpired = handler
    }

    func clearCredentials() {
        token = nil
        deviceId = nil
        refreshToken = nil
        refreshTask?.cancel()
        refreshTask = nil
    }

    // MARK: auth

    /// Начинает регистрацию: сервер отправляет код на email и не создаёт
    /// аккаунт до подтверждения.
    func startRegistration(email: String, username: String, displayName: String,
                           accountKey: String, recovery: RecoveryRegistration,
                           device: RegistrationDevice,
                           attestation: APIAttestation?,
                           captchaToken: String?) async throws -> APIRegistrationStart {
        struct Body: Encodable {
            let email: String
            let username: String
            let displayName: String
            let accountPublicKey: String
            let recovery: RecoveryRegistration
            let device: RegistrationDevice
            let attestation: APIAttestation?
            let captchaToken: String?
            enum CodingKeys: String, CodingKey {
                case email, username, recovery, device, attestation
                case displayName = "display_name"
                case accountPublicKey = "account_public_key"
                case captchaToken = "captcha_token"
            }
        }
        return try await request(
            "POST", "/v1/registrations",
            body: Body(email: email, username: username, displayName: displayName,
                       accountPublicKey: accountKey, recovery: recovery, device: device,
                       attestation: attestation, captchaToken: captchaToken),
            authenticated: false)
    }

    func verifyRegistration(intentId: String, code: String) async throws -> APIRegistrationResult {
        struct Body: Encodable { let code: String }
        return try await request("POST", "/v1/registrations/\(intentId)/verify",
                                 body: Body(code: code), authenticated: false)
    }

    func resendRegistration(intentId: String) async throws -> APIRegistrationStart {
        try await request("POST", "/v1/registrations/\(intentId)/resend",
                          body: Optional<Empty>.none, authenticated: false)
    }

    func registrationStatus(intentId: String) async throws -> APIRegistrationStatus {
        try await request("GET", "/v1/registrations/\(intentId)",
                          body: Optional<Empty>.none, authenticated: false)
    }

    func attestationChallenge(platform: String) async throws -> APIAttestationChallenge {
        struct Body: Encodable { let platform: String }
        return try await request("POST", "/v1/attestation/challenge",
                                 body: Body(platform: platform), authenticated: false)
    }

    func clientConfig() async throws -> APIClientConfig {
        try await request("GET", "/v1/config", body: Optional<Empty>.none, authenticated: false)
    }

    func emailStatus() async throws -> APIEmailStatus {
        try await request("GET", "/v1/me/email", body: Optional<Empty>.none)
    }

    func startEmailChange(email: String) async throws -> APIEmailChangeStart {
        struct Body: Encodable { let email: String }
        return try await request("POST", "/v1/me/email/change", body: Body(email: email))
    }

    func confirmEmailChange(changeId: String, code: String) async throws -> APIEmailStatus {
        struct Body: Encodable {
            let changeId: String
            let code: String
            enum CodingKeys: String, CodingKey {
                case code
                case changeId = "change_id"
            }
        }
        // Ответ подтверждения не совпадает по форме с GET, поэтому читаем
        // только факт успеха и обновляем статус отдельным запросом.
        struct Ack: Decodable { let email: String }
        let _: Ack = try await request("POST", "/v1/me/email/confirm",
                                       body: Body(changeId: changeId, code: code))
        return try await emailStatus()
    }

    func resendEmailChange(changeId: String) async throws -> APIEmailChangeStart {
        struct Body: Encodable {
            let changeId: String
            enum CodingKeys: String, CodingKey { case changeId = "change_id" }
        }
        return try await request("POST", "/v1/me/email/resend", body: Body(changeId: changeId))
    }

    // MARK: доверие и жалобы

    func restrictions() async throws -> APIRestrictions {
        try await request("GET", "/v1/me/restrictions", body: Optional<Empty>.none)
    }

    /// Апелляция привязывается сервером к активному действию модератора, а не
    /// к тому, что клиент прислал: подставить чужой action_id нельзя.
    func createAppeal(text: String) async throws -> APIAppealReceipt {
        struct Body: Encodable { let text: String }
        return try await request("POST", "/v1/appeals", body: Body(text: text))
    }

    func block(userID: String) async throws {
        let _: Empty = try await request("POST", "/v1/blocks/\(userID)",
                                         body: Optional<Empty>.none)
    }

    func unblock(userID: String) async throws {
        let _: Empty = try await request("DELETE", "/v1/blocks/\(userID)",
                                         body: Optional<Empty>.none)
    }

    func reportUser(userID: String, category: String, note: String?) async throws {
        struct Body: Encodable {
            let targetUserID: String
            let category: String
            let note: String?
            enum CodingKeys: String, CodingKey {
                case category, note
                case targetUserID = "target_user_id"
            }
        }
        let _: Empty = try await request("POST", "/v1/reports",
                                         body: Body(targetUserID: userID,
                                                    category: category,
                                                    note: note))
    }

    /// Жалоба указывает на сообщение: сервер сам определяет автора и чат, так
    /// что клиент не может пожаловаться на человека, которого не видел.
    func report(messageId: String, category: String) async throws {
        struct Body: Encodable {
            let messageId: String
            let category: String
            enum CodingKeys: String, CodingKey {
                case category
                case messageId = "message_id"
            }
        }
        let _: Empty = try await request("POST", "/v1/reports",
                                         body: Body(messageId: messageId, category: category))
    }

    /// Чем доказывается право на аккаунт. Ровно одно значение за вызов.
    enum RecoveryCredential {
        /// Производный секрет ключа — обычный вход на этом же устройстве.
        case secret(Data)
        /// Билет из /v1/recovery/fetch — вход после восстановления на новом.
        case ticket(String)
        /// Сырой ключ. Только для аккаунтов, созданных до escrow.
        case legacyKey(String)
    }

    func login(username: String, credential: RecoveryCredential, device: DevicePayload) async throws -> LoginResult {
        struct Body: Encodable {
            let username: String
            let recoveryKey: String?
            let authSecret: String?
            let recoveryTicket: String?
            let device: DevicePayload
            enum CodingKeys: String, CodingKey {
                case username, device
                case recoveryKey = "recovery_key"
                case authSecret = "auth_secret"
                case recoveryTicket = "recovery_ticket"
            }
        }
        var recoveryKey: String?
        var authSecret: String?
        var ticket: String?
        switch credential {
        case .secret(let value): authSecret = value.base64EncodedString()
        case .ticket(let value): ticket = value
        case .legacyKey(let value): recoveryKey = value
        }
        return try await request("POST", "/v1/auth/login",
                                 body: Body(username: username, recoveryKey: recoveryKey,
                                            authSecret: authSecret, recoveryTicket: ticket, device: device),
                                 authenticated: false)
    }

    struct EscrowFetch: Decodable {
        let ticket: String
        let expiresIn: Int
        let accountId: String
        let escrow: EscrowPayload

        enum CodingKeys: String, CodingKey {
            case ticket, escrow
            case expiresIn = "expires_in"
            case accountId = "account_id"
        }
    }

    /// Забирает запечатанный ключ аккаунта. Без сессии: нового устройства ещё
    /// нет в системе, и единственное доказательство — производный секрет.
    func fetchEscrow(username: String, authSecret: Data) async throws -> EscrowFetch {
        struct Body: Encodable {
            let username: String
            let authSecret: String
            enum CodingKeys: String, CodingKey {
                case username
                case authSecret = "auth_secret"
            }
        }
        return try await request("POST", "/v1/recovery/fetch",
                                 body: Body(username: username,
                                            authSecret: authSecret.base64EncodedString()),
                                 authenticated: false)
    }

    struct RecoveryStatus: Decodable {
        let scheme: String
        let hasEscrow: Bool
        let updatedAt: String?

        enum CodingKeys: String, CodingKey {
            case scheme
            case hasEscrow = "has_escrow"
            case updatedAt = "updated_at"
        }
    }

    func recoveryStatus() async throws -> RecoveryStatus {
        try await request("GET", "/v1/recovery/status", body: Optional<Empty>.none)
    }

    /// Перевыпуск ключа. Требует текущий ключ: одной сессии для этого мало,
    /// иначе угнанный токен позволял бы запереть владельца снаружи.
    func rotateRecovery(currentSecret: Data, newSecret: Data, escrow: EscrowPayload) async throws {
        struct Body: Encodable {
            let currentAuthSecret: String
            let authSecret: String
            let escrow: EscrowPayload
            enum CodingKeys: String, CodingKey {
                case escrow
                case currentAuthSecret = "current_auth_secret"
                case authSecret = "auth_secret"
            }
        }
        let _: Empty = try await request("POST", "/v1/recovery/rotate",
                                         body: Body(currentAuthSecret: currentSecret.base64EncodedString(),
                                                    authSecret: newSecret.base64EncodedString(),
                                                    escrow: escrow))
    }

    /// Explicit refresh used at launch. Goes through the same single-flight
    /// path as automatic 401 recovery, so a launch race cannot rotate the
    /// refresh token twice.
    func refresh(refreshToken: String) async throws -> TokenPair {
        self.refreshToken = refreshToken
        return try await coordinatedRefresh()
    }

    func logout() async throws {
        let _: Empty = try await request("POST", "/v1/auth/logout", body: Optional<Empty>.none)
    }

    // MARK: профиль

    func me() async throws -> APIUser {
        try await request("GET", "/v1/users/me", body: Optional<Empty>.none)
    }

    func updateMe(displayName: String, bio: String, username: String? = nil) async throws -> APIUser {
        struct Body: Encodable {
            let displayName: String
            let bio: String
            let username: String?
            enum CodingKeys: String, CodingKey {
                case displayName = "display_name"
                case bio
                case username
            }
        }
        return try await request("PATCH", "/v1/users/me",
                                 body: Body(displayName: displayName, bio: bio, username: username))
    }

    /// Фото профиля: multipart, один запрос. Сервер сам решает, как назвать
    /// файл, и возвращает уже обновлённого пользователя с avatar_url.
    func profilePhotos(userID: String) async throws -> [String] {
        try await request("GET", "/v1/users/\(userID)/photos", body: Optional<Empty>.none)
    }

    func changeProfilePhoto(id: String, delete: Bool) async throws -> APIUser {
        let path = "/v1/users/me/photos/" + id + (delete ? "" : "/primary")
        return try await request(delete ? "DELETE" : "PUT", path, body: Optional<Empty>.none)
    }

    func uploadAvatar(data: Data, galleryOwner: String? = nil) async throws -> APIUser {
        let boundary = "nexus-\(UUID().uuidString)"
        var body = Data()
        func append(_ text: String) { body.append(Data(text.utf8)) }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"avatar.jpg\"\r\n")
        append("Content-Type: image/jpeg\r\n\r\n")
        body.append(data)
        append("\r\n--\(boundary)--\r\n")

        func makeRequest() -> URLRequest {
            var req = URLRequest(url: url(galleryOwner == nil ? "/v1/users/me/avatar" : "/v1/users/me/photos"))
            if let galleryOwner { req.setValue(galleryOwner, forHTTPHeaderField: "X-Profile-Owner") }
            req.httpMethod = "POST"
            req.timeoutInterval = 60
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
            if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            if let deviceId { req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id") }
            req.httpBody = body
            return req
        }

        var (payload, response) = try await urlSession.data(for: makeRequest())
        if let http = response as? HTTPURLResponse, http.statusCode == 401 {
            _ = try await coordinatedRefresh()
            (payload, response) = try await urlSession.data(for: makeRequest())
        }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw decodeError(payload, status: http.statusCode)
        }
        return try JSONDecoder().decode(APIUser.self, from: payload)
    }

    func deleteAvatar() async throws -> APIUser {
        try await request("DELETE", "/v1/users/me/avatar", body: Optional<Empty>.none)
    }

    func searchUsers(_ query: String) async throws -> [APIUser] {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        return try await request("GET", "/v1/users/search?q=\(encoded)", body: Optional<Empty>.none)
    }

    func appearance() async throws -> APIAppearance {
        try await request("GET", "/v1/me/appearance", body: Optional<Empty>.none)
    }

    func putAppearance(_ payload: AppearancePayload) async throws {
        struct Body: Encodable {
            let appearance: AppearancePayload
        }
        let _: Empty = try await request("PUT", "/v1/me/appearance",
                                         body: Body(appearance: payload))
    }

    func user(id: String) async throws -> APIUser {
        try await request("GET", "/v1/users/\(id)", body: Optional<Empty>.none)
    }

    /// Присутствие человека для шапки диалога. Что именно показывать, решает
    /// сервер: настройки приватности могут скрыть статус и время визита,
    /// поэтому все поля ответа допускают nil. Ошибка запроса — это «нет
    /// данных», вызывающая сторона не рисует индикатор и не показывает алерт.
    func userPresence(userID: String) async throws -> APIPresence {
        try await request("GET", "/v1/users/\(userID)/presence", body: Optional<Empty>.none)
    }

    /// Кто видит последнюю активность и статус «в сети». Сервер возвращает
    /// действующую настройку целиком: списки allow/never приходят вместе с
    /// режимом, поэтому клиент никогда не дорисовывает их сам.
    func presencePrivacy() async throws -> APIPresencePrivacy {
        try await request("GET", "/v1/privacy/presence", body: Optional<Empty>.none)
    }

    /// Сохраняет настройку атомарно: режим и оба списка едут одним PUT.
    /// Ответ — то, что действительно записалось, и именно его нужно показывать.
    func putPresencePrivacy(_ privacy: APIPresencePrivacy) async throws -> APIPresencePrivacy {
        try await request("PUT", "/v1/privacy/presence", body: privacy)
    }

    func lookup(username: String) async throws -> APIUser {
        let encoded = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        return try await request("GET", "/v1/lookup/username/\(encoded)",
                                 body: Optional<Empty>.none, authenticated: false)
    }

    // MARK: чаты

    func chats() async throws -> [APIChat] {
        try await request("GET", "/v1/chats", body: Optional<Empty>.none)
    }

    /// Открывает (и при первом обращении создаёт) чат с официальным NEXUS.
    /// Нужен аккаунтам, созданным до появления канала: без этого вызова
    /// официальный чат появился бы только вместе с первым уведомлением.
    func systemChat() async throws -> APISystemChat {
        try await request("GET", "/v1/system/chat", body: Optional<Empty>.none)
    }

    func createDirectChat(peerId: String) async throws -> APIChat {
        struct Body: Encodable {
            let peerId: String
            enum CodingKeys: String, CodingKey { case peerId = "peer_id" }
        }
        return try await request("POST", "/v1/chats/direct", body: Body(peerId: peerId))
    }

    // MARK: группы

    func savedMessages() async throws -> APIChat {
        try await request("POST", "/v1/chats/saved", body: Empty())
    }

    func createGroup(title: String, memberIds: [String]) async throws -> APIChat {
        struct Body: Encodable {
            let title: String
            let memberIds: [String]
            enum CodingKeys: String, CodingKey {
                case title
                case memberIds = "member_ids"
            }
        }
        return try await request("POST", "/v1/chats/group",
                                 body: Body(title: title, memberIds: memberIds))
    }

    func chatMembers(chatId: String) async throws -> [APIChatMember] {
        let page: ChatMemberPage = try await request("GET", "/v1/chats/\(chatId)/members",
                                                     body: Optional<Empty>.none)
        return page.data
    }

    func addChatMember(chatId: String, userId: String,
                       commit: String?, welcome: String?) async throws -> APIChat {
        struct Body: Encodable {
            let userId: String
            let commit: String?
            let welcome: String?
            enum CodingKeys: String, CodingKey {
                case userId = "user_id"
                case commit, welcome
            }
        }
        return try await request("POST", "/v1/chats/\(chatId)/members",
                                 body: Body(userId: userId, commit: commit, welcome: welcome))
    }

    func removeChatMember(chatId: String, userId: String, commit: String?) async throws {
        struct Body: Encodable { let commit: String? }
        try await requestNoContent("POST", "/v1/chats/\(chatId)/members/\(userId)/remove",
                                   body: Body(commit: commit))
    }

    func deleteChat(chatId: String, commit: String?) async throws {
        struct Body: Encodable { let commit: String? }
        try await requestNoContent("DELETE", "/v1/chats/\(chatId)", body: Body(commit: commit))
    }

    func renameChat(chatId: String, title: String) async throws -> APIChat {
        struct Body: Encodable { let title: String }
        return try await request("PATCH", "/v1/chats/\(chatId)", body: Body(title: title))
    }

    func messages(chatId: String, before: Int64? = nil, limit: Int = 50) async throws -> MessagesPage {
        var path = "/v1/chats/\(chatId)/messages?limit=\(limit)"
        if let before { path += "&before_seq=\(before)" }
        return try await request("GET", path, body: Optional<Empty>.none)
    }

    func read(chatId: String, seq: Int64) async throws {
        struct Body: Encodable { let seq: Int64 }
        let _: Empty = try await request("POST", "/v1/chats/\(chatId)/read", body: Body(seq: seq))
    }

    func sendEnvelope<P: Encodable>(chatId: String,
                                    clientMsgId: String,
                                    type: String,
                                    payload: P,
                                    replyTo: String? = nil) async throws -> SendResult {
        let envelope = Envelope(clientMsgId: clientMsgId, type: type, payload: payload, replyTo: replyTo)
        return try await request("POST", "/v1/chats/\(chatId)/messages", body: envelope)
    }

    /// Правка — это новый шифротекст для той же строки. Сервер не читает
    /// содержимое, поэтому проверяет только автора и тип конверта.
    func editMessage(chatId: String, messageId: String, payload: CiphertextPayload) async throws -> APIMessage {
        struct Body: Encodable { let payload: CiphertextPayload }
        return try await request("PATCH", "/v1/chats/\(chatId)/messages/\(messageId)",
                                 body: Body(payload: payload))
    }

    func deleteMessage(chatId: String, messageId: String) async throws {
        try await requestNoContent("DELETE", "/v1/chats/\(chatId)/messages/\(messageId)", body: Optional<Empty>.none)
    }

    func setReaction(chatId: String, messageId: String, emoji: String) async throws -> [APIReaction] {
        struct Body: Encodable { let emoji: String }
        struct Response: Decodable { let reactions: [APIReaction] }
        let response: Response = try await request("PUT",
                                                   "/v1/chats/\(chatId)/messages/\(messageId)/reaction",
                                                   body: Body(emoji: emoji))
        return response.reactions
    }

    func removeReaction(chatId: String, messageId: String) async throws -> [APIReaction] {
        struct Response: Decodable { let reactions: [APIReaction] }
        let response: Response = try await request("DELETE",
                                                   "/v1/chats/\(chatId)/messages/\(messageId)/reaction",
                                                   body: Optional<Empty>.none)
        return response.reactions
    }

    /// Личные настройки чата: закрепить и/или заглушить до момента.
    /// Двойной optional у mutedUntil: nil — «не трогать», .some(nil) — «снять».
    func updateChat(chatId: String, pinned: Bool? = nil, mutedUntil: String?? = nil) async throws -> APIChat {
        struct Body: Encodable {
            let pinned: Bool?
            let mutedUntil: String?
            let clearMute: Bool

            enum CodingKeys: String, CodingKey {
                case pinned
                case mutedUntil = "muted_until"
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeIfPresent(pinned, forKey: .pinned)
                if clearMute {
                    try container.encodeNil(forKey: .mutedUntil)
                } else {
                    try container.encodeIfPresent(mutedUntil, forKey: .mutedUntil)
                }
            }
        }
        let clear = mutedUntil.map { $0 == nil } ?? false
        let body = Body(pinned: pinned,
                        mutedUntil: mutedUntil.flatMap { $0 },
                        clearMute: clear)
        return try await request("PATCH", "/v1/chats/\(chatId)", body: body)
    }

    // MARK: вложения

    func initUpload(chatId: String, size: Int64, chunkSize: Int, totalChunks: Int,
                    sha256: Data, kind: String) async throws -> UploadInit {
        struct Body: Encodable {
            let chatId: String
            let size: Int64
            let chunkSize: Int
            let totalChunks: Int
            let sha256: String
            let mime: String
            let kind: String
            enum CodingKeys: String, CodingKey {
                case size, sha256, mime, kind
                case chatId = "chat_id"
                case chunkSize = "chunk_size"
                case totalChunks = "total_chunks"
            }
        }
        return try await request("POST", "/v1/attachments/uploads",
                                 body: Body(chatId: chatId, size: size, chunkSize: chunkSize,
                                            totalChunks: totalChunks,
                                            sha256: sha256.base64EncodedString(),
                                            mime: "application/octet-stream", kind: kind))
    }

    /// What the server already has, so a retry after a broken connection can
    /// continue instead of re-uploading every chunk.
    func uploadStatus(uploadId: String) async throws -> UploadState {
        try await request("GET", "/v1/attachments/uploads/\(uploadId)", body: Optional<Empty>.none)
    }

    func uploadChunk(uploadId: String, index: Int, data: Data) async throws {
        try await uploadChunk(uploadId: uploadId, index: index, data: data, allowRetry: true)
    }

    private func uploadChunk(uploadId: String, index: Int, data: Data, allowRetry: Bool) async throws {
        var req = URLRequest(url: url("/v1/attachments/uploads/\(uploadId)/chunks/\(index)"))
        req.httpMethod = "PUT"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let deviceId { req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id") }
        req.httpBody = data

        let (body, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 401, allowRetry {
            do {
                _ = try await coordinatedRefresh()
            } catch {
                onSessionExpired?()
                throw SessionExpiredError()
            }
            return try await uploadChunk(uploadId: uploadId, index: index, data: data, allowRetry: false)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw decodeError(body, status: http.statusCode)
        }
    }

    func completeUpload(uploadId: String) async throws -> AttachmentReceipt {
        try await request("POST", "/v1/attachments/uploads/\(uploadId)/complete",
                          body: Optional<Empty>.none)
    }

    func abortUpload(uploadId: String) async throws {
        let _: Empty = try await request("DELETE", "/v1/attachments/uploads/\(uploadId)",
                                         body: Optional<Empty>.none)
    }

    /// Downloads the ciphertext to a temporary file. Returning a file URL
    /// instead of Data keeps a 500 MiB video out of memory.
    func downloadAttachment(id: String) async throws -> URL {
        try await downloadAttachment(id: id, allowRetry: true)
    }

    private func downloadAttachment(id: String, allowRetry: Bool) async throws -> URL {
        var req = URLRequest(url: url("/v1/attachments/\(id)"))
        req.httpMethod = "GET"
        req.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let deviceId { req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id") }

        let (file, response) = try await urlSession.download(for: req)
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: file)
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 401, allowRetry {
            try? FileManager.default.removeItem(at: file)
            do {
                _ = try await coordinatedRefresh()
            } catch {
                onSessionExpired?()
                throw SessionExpiredError()
            }
            return try await downloadAttachment(id: id, allowRetry: false)
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = (try? Data(contentsOf: file)) ?? Data()
            try? FileManager.default.removeItem(at: file)
            throw decodeError(body, status: http.statusCode)
        }
        return file
    }

    // MARK: устройства и ключи

    func devices() async throws -> [APIDevice] {
        try await request("GET", "/v1/devices", body: Optional<Empty>.none)
    }

    /// Revocation is authorised by the account key, not by the session: the
    /// server verifies an Ed25519 signature over
    /// `nexus-revoke-v1|userId|deviceId|issuedAt`. Sending an empty body (as
    /// the previous client did) is rejected with 400.
    func revokeDevice(id: String, issuedAt: String, signature: String) async throws {
        struct Body: Encodable {
            let issuedAt: String
            let signature: String
            enum CodingKeys: String, CodingKey {
                case issuedAt = "issued_at"
                case signature
            }
        }
        let _: Empty = try await request("POST", "/v1/devices/\(id)/revoke",
                                         body: Body(issuedAt: issuedAt, signature: signature))
    }

    /// How many unconsumed one-time KeyPackages this device has on the server.
    /// Used to avoid publishing a new package on every launch.
    func keyPackageStatus() async throws -> Int {
        guard let deviceId, !deviceId.isEmpty else { return 0 }
        struct Response: Decodable { let available: Int }
        let response: Response = try await request("GET", "/v1/devices/\(deviceId)/keypackages",
                                                   body: Optional<Empty>.none)
        return response.available
    }

    func uploadKeyPackage(_ keyPackage: Data) async throws {
        guard let deviceId, !deviceId.isEmpty else { return }
        struct Body: Encodable {
            let keyPackage: String
            enum CodingKeys: String, CodingKey { case keyPackage = "key_package" }
        }
        let _: Empty = try await request("POST", "/v1/devices/\(deviceId)/keypackages",
                                         body: Body(keyPackage: keyPackage.base64EncodedString()))
    }

    func keyPackage(userId: String) async throws -> Data {
        try await keyPackageWithDevice(userId: userId).package
    }

    /// То же, но с идентификатором устройства: клиенту нужно знать, чей это
    /// лист, чтобы не добавить одно устройство дважды.
    func keyPackageWithDevice(userId: String) async throws -> (deviceId: String, package: Data) {
        let response: KeyPackageResponse = try await request("GET", "/v1/users/\(userId)/keypackage",
                                                            body: Optional<Empty>.none)
        guard let data = Data(base64Encoded: response.keyPackage) else {
            throw APIError(code: "invalid_keypackage", detail: "Сервер вернул некорректный ключ")
        }
        return (response.deviceId, data)
    }

    // MARK: транспорт

    /// One-time ticket for the WebSocket upgrade. Short-lived by design: it is
    /// burned on first use, so leaking it in a proxy log is not equivalent to
    /// leaking the access token.
    func wsTicket() async throws -> String {
        struct Response: Decodable {
            let ticket: String
            let expiresIn: Int
            enum CodingKeys: String, CodingKey {
                case ticket
                case expiresIn = "expires_in"
            }
        }
        let response: Response = try await request("POST", "/v1/ws-ticket",
                                                   body: Optional<Empty>.none)
        return response.ticket
    }

    /// Builds the wss:// URL for the delivery stream from the same base URL the
    /// REST client uses, so there is no second place to configure.
    func webSocketURL(ticket: String, sinceSeq: Int64) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.path = "/v1/ws"
        components.queryItems = [
            URLQueryItem(name: "ticket", value: ticket),
            URLQueryItem(name: "since_seq", value: String(sinceSeq))
        ]
        return components.url
    }

    /// Адрес эфемерного сокета присутствия (`/v1/ws/presence`). Это отдельный
    /// от последовательного outbox-потока канал: у presence/typing нет seq,
    /// они не сохраняются и не подтверждаются, а тикет — тот же одноразовый.
    func presenceWebSocketURL(ticket: String) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.path = "/v1/ws/presence"
        components.queryItems = [URLQueryItem(name: "ticket", value: ticket)]
        return components.url
    }

    private func url(_ path: String) -> URL {
        URL(string: path, relativeTo: baseURL)?.absoluteURL ?? baseURL
    }

    func request<T: Decodable, B: Encodable>(_ method: String,
                                                     _ path: String,
                                                     body: B?,
                                                     authenticated: Bool = true,
                                                     allowRetry: Bool = true) async throws -> T {
        let data = try await perform(method, path, body: body, authenticated: authenticated, allowRetry: allowRetry)
        if let empty = Empty() as? T { return empty }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Same transport as `request`, for endpoints that answer 204 or whose
    /// body the caller does not need. Decoding an empty body as JSON would
    /// fail, so this path returns nothing at all.
    func requestNoContent<B: Encodable>(_ method: String, _ path: String, body: B?) async throws {
        _ = try await perform(method, path, body: body, authenticated: true, allowRetry: true)
    }

    private func perform<B: Encodable>(_ method: String,
                                       _ path: String,
                                       body: B?,
                                       authenticated: Bool,
                                       allowRetry: Bool) async throws -> Data {
        var req = URLRequest(url: url(path))
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if authenticated, let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if (authenticated || !path.hasPrefix("/v1/stickers/")), let deviceId {
            req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        }
        req.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
        if let body {
            req.httpBody = try JSONEncoder().encode(body)
        }

        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        // Протухший access-токен: один раз обновляем пару и повторяем запрос.
        if http.statusCode == 401, authenticated, allowRetry {
            do {
                _ = try await coordinatedRefresh()
            } catch {
                onSessionExpired?()
                throw SessionExpiredError()
            }
            return try await perform(method, path, body: body, authenticated: authenticated, allowRetry: false)
        }

        guard (200..<300).contains(http.statusCode) else {
            throw decodeError(data, status: http.statusCode)
        }
        return data
    }

    private func coordinatedRefresh() async throws -> TokenPair {
        if let existing = refreshTask {
            return try await existing.value
        }
        guard let refresh = refreshToken else { throw SessionExpiredError() }
        let session = urlSession
        let base = baseURL
        let task = Task<TokenPair, Error> {
            try await APIClient.performRefresh(refresh, baseURL: base, session: session)
        }
        refreshTask = task
        defer { refreshTask = nil }

        let pair = try await task.value
        token = pair.accessToken
        refreshToken = pair.refreshToken
        onTokensRefreshed?(pair)
        return pair
    }

    private static func performRefresh(_ refresh: String,
                                       baseURL: URL,
                                       session: URLSession) async throws -> TokenPair {
        var req = URLRequest(url: URL(string: "/v1/auth/refresh", relativeTo: baseURL)?.absoluteURL ?? baseURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["refresh_token": refresh])

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SessionExpiredError()
        }
        return try JSONDecoder().decode(TokenPair.self, from: data)
    }

    private func decodeError(_ data: Data, status: Int) -> Error {
        if let apiError = try? JSONDecoder().decode(APIError.self, from: data) {
            return apiError
        }
        return APIError(code: "http_\(status)", detail: nil)
    }

    // MARK: - feed media

    /// Public post attachments are multipart, not JSON: an 8 MiB photo would
    /// become 11 MiB of base64 and hit the JSON body limit for no reason.
    func uploadFeedMedia(data: Data, filename: String) async throws -> FeedMediaUpload {
        let boundary = "nexus-\(UUID().uuidString)"
        var body = Data()
        func append(_ text: String) {
            body.append(Data(text.utf8))
        }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n")
        append("Content-Type: application/octet-stream\r\n\r\n")
        body.append(data)
        append("\r\n--\(boundary)--\r\n")

        func makeRequest() -> URLRequest {
            var req = URLRequest(url: url("/v1/feed/media"))
            req.httpMethod = "POST"
            req.timeoutInterval = 60
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
            if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            if let deviceId { req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id") }
            req.httpBody = body
            return req
        }

        var (payload, response) = try await urlSession.data(for: makeRequest())
        if let http = response as? HTTPURLResponse, http.statusCode == 401 {
            _ = try await coordinatedRefresh()
            (payload, response) = try await urlSession.data(for: makeRequest())
        }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw decodeError(payload, status: http.statusCode)
        }
        return try JSONDecoder().decode(FeedMediaUpload.self, from: payload)
    }

    func uploadFeedVideo(_ video: FeedVideoDraft) async throws -> FeedMediaUpload {
        let boundary = "nexus-\(UUID().uuidString)"
        let file = try video.multipart(boundary: boundary)
        defer { try? FileManager.default.removeItem(at: file) }
        let owner = deviceId
        for attempt in 0...1 {
            try Task.checkCancellation()
            guard owner == deviceId else { throw SessionExpiredError() }
            var req = URLRequest(url: url("/v1/feed/media"))
            req.httpMethod = "POST"
            req.timeoutInterval = 180
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
            if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            if let deviceId { req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id") }
            let (payload, response) = try await urlSession.upload(for: req, fromFile: file)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard owner == deviceId else { throw SessionExpiredError() }
            if http.statusCode == 401 && attempt == 0 {
                _ = try await coordinatedRefresh()
                continue
            }
            guard (200..<300).contains(http.statusCode) else { throw decodeError(payload, status: http.statusCode) }
            let media = try JSONDecoder().decode(FeedMediaUpload.self, from: payload)
            guard media.kind == "video" else { throw URLError(.cannotParseResponse) }
            return media
        }
        throw SessionExpiredError()
    }

    // MARK: push-токены

    /// Регистрирует push-токен этого устройства (`PUT /v1/devices/{id}/push-token`).
    ///
    /// Один и тот же эндпоинт принимает и alert-токен (APNs/FCM), и отдельный
    /// PushKit VoIP-токен: сервер хранит их раздельно, поэтому `voip: true`
    /// никогда не затирает alert-токен. `environment` — "sandbox" для
    /// dev-подписи и "production" для TestFlight/App Store: APNs отвечает
    /// BadDeviceToken, если окружение не совпало с подписью билда, поэтому
    /// угадывать его на клиенте нельзя.
    func putPushToken(provider: String,
                      token: String,
                      environment: String,
                      voip: Bool) async throws {
        guard let deviceId, !deviceId.isEmpty else {
            throw APIError(code: "device_error", detail: "Устройство не инициализировано")
        }
        struct Body: Encodable {
            let provider: String
            let token: String
            let environment: String
            let voip: Bool
        }
        let _: Empty = try await request("PUT", "/v1/devices/\(deviceId)/push-token",
                                         body: Body(provider: provider,
                                                    token: token,
                                                    environment: environment,
                                                    voip: voip))
    }

    func deletePushToken(for expectedDevice: String) async throws {
        guard deviceId == expectedDevice else { return }
        let _: Empty = try await request("DELETE", "/v1/devices/\(expectedDevice)/push-token",
                                         body: Optional<Empty>.none)
    }

    // MARK: - сырые запросы

    /// Запрос с бинарным телом или не-JSON ответом (bundle стикер-набора).
    /// Авторизация, refresh и X-Device-Id — те же, что у `perform`; не-2xx
    /// превращается в APIError так же. Метод internal, чтобы стикерная часть
    /// жила в отдельном файле и не трогала JSON-транспорт.
    func rawRequest(_ method: String,
                    _ path: String,
                    body: Data? = nil,
                    headers: [String: String] = [:],
                    authenticated: Bool = true,
                    allowRetry: Bool = true) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url(path))
        req.httpMethod = method
        req.timeoutInterval = 60
        req.httpBody = body
        req.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
        for (name, value) in headers {
            req.setValue(value, forHTTPHeaderField: name)
        }
        if authenticated, let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let deviceId {
            req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        }
        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 401, authenticated, allowRetry {
            do {
                _ = try await coordinatedRefresh()
            } catch {
                onSessionExpired?()
                throw SessionExpiredError()
            }
            return try await rawRequest(method, path, body: body, headers: headers,
                                        authenticated: authenticated, allowRetry: false)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw decodeError(data, status: http.statusCode)
        }
        return (data, http)
    }
}

// MARK: - Звонки

/// Вид звонка. Сервер сейчас отдаёт только audio/video; незнакомое значение
/// считается аудиозвонком, потому что включать камеру по догадке нельзя.
enum APICallKind: String, Decodable, Equatable {
    case audio
    case video

    init(from decoder: Decoder) throws {
        let raw = ((try? decoder.singleValueContainer().decode(String.self)) ?? "").lowercased()
        switch raw {
        case "video", "videocall", "video_call":
            self = .video
        default:
            self = .audio
        }
    }

    var title: String {
        self == .video ? "Видеозвонок" : "Аудиозвонок"
    }

    var shortTitle: String {
        self == .video ? "видео" : "аудио"
    }
}

/// Параметры подключения к SFU. Токен LiveKit персональный: он выдаётся на
/// устройство и живёт минуты, в WS-событиях его нет (outbox долговечный),
/// поэтому после accept токен берут из REST-ответа или `GET /v1/calls/{id}`.
struct APICallLiveKit: Decodable, Equatable {
    let url: String
    let token: String
    let room: String?
    let identity: String?
    let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case url, token, room, identity
        case expiresAt = "expires_at"
    }

    /// Параметры полные только если есть и адрес, и токен: подключиться к
    /// комнате без токена нельзя, а «наполовину» медиа — не медиа.
    var isUsable: Bool {
        !url.isEmpty && !token.isEmpty
    }
}

/// Звонок из `GET/POST /v1/calls…` и из WS-событий `call.*`. Поля совпадают
/// с APICall в internal/mvp/calls.go: call_id, chat_id, initiator_id, kind,
/// status, started_at, answered_at, ended_at, end_reason, ring_expires_at,
/// peer, livekit. WS-пейлоад дополнительно несёт actor_id (кто инициировал
/// событие; пусто у серверного таймаута).
struct APICall: Decodable, Identifiable, Equatable {
    let id: String
    let chatId: String
    let initiatorId: String
    let kind: APICallKind
    /// ringing | active | ended | missed | declined | busy | failed.
    /// Хранится строкой: новый статус сервера не должен превращаться в
    /// «активный» на старом клиенте.
    let status: String
    let startedAt: String?
    let answeredAt: String?
    let endedAt: String?
    let endReason: String?
    /// Когда сервер перестанет ждать ответа (started_at + 30 c).
    let ringExpiresAt: String?
    let peer: APIUser?
    let livekit: APICallLiveKit?
    let actorId: String?
    /// Только у ответа на создание: запрос с тем же client_call_id повторён.
    let duplicate: Bool?

    enum CodingKeys: String, CodingKey {
        case id = "call_id"
        case chatId = "chat_id"
        case initiatorId = "initiator_id"
        case kind, status, state, peer, livekit, duplicate
        case startedAt = "started_at"
        case answeredAt = "answered_at"
        case endedAt = "ended_at"
        case endReason = "end_reason"
        case ringExpiresAt = "ring_expires_at"
        case actorId = "actor_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let id = try c.decodeIfPresent(String.self, forKey: .id), !id.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: c,
                                                   debugDescription: "call_id отсутствует")
        }
        self.id = id
        chatId = try c.decodeIfPresent(String.self, forKey: .chatId) ?? ""
        initiatorId = try c.decodeIfPresent(String.self, forKey: .initiatorId) ?? ""
        kind = (try? c.decodeIfPresent(APICallKind.self, forKey: .kind)) ?? .audio
        // В REST статус называется status; в WS-пейлоаде сервер дублирует его
        // как state. Принимаем оба, иначе событие потерялось бы целиком.
        let rawStatus = try c.decodeIfPresent(String.self, forKey: .status)
        let rawState = try c.decodeIfPresent(String.self, forKey: .state)
        status = (rawStatus ?? rawState) ?? "failed"
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt)
        answeredAt = try c.decodeIfPresent(String.self, forKey: .answeredAt)
        endedAt = try c.decodeIfPresent(String.self, forKey: .endedAt)
        endReason = try c.decodeIfPresent(String.self, forKey: .endReason)
        ringExpiresAt = try c.decodeIfPresent(String.self, forKey: .ringExpiresAt)
        // Чужой профиль и параметры SFU необязательны: звонок без них
        // остаётся звонком, но медиа тогда честно недоступно.
        peer = try? c.decodeIfPresent(APIUser.self, forKey: .peer)
        livekit = try? c.decodeIfPresent(APICallLiveKit.self, forKey: .livekit)
        actorId = try c.decodeIfPresent(String.self, forKey: .actorId)
        duplicate = try c.decodeIfPresent(Bool.self, forKey: .duplicate)
    }

    var isRinging: Bool { status == "ringing" }
    var isActive: Bool { status == "active" }
    /// Терминальное состояние: звонок больше не может стать активным.
    var isTerminal: Bool { !isRinging && !isActive }
}

/// `GET /v1/calls/history` — новые звонки первыми, курсором служит call_id.
struct APICallHistoryPage: Decodable {
    let calls: [APICall]
    let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case calls
        case hasMore = "has_more"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        calls = (try? c.decodeIfPresent([APICall].self, forKey: .calls)) ?? []
        hasMore = (try? c.decodeIfPresent(Bool.self, forKey: .hasMore)) ?? false
    }
}

// MARK: - Hex

extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var data = Data(capacity: hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}
