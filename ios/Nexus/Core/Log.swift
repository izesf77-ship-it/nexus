//
//  Log.swift
//  NEXUS
//
//  Одна точка для диагностики. Сюда не попадают ни шифротекст, ни ключи —
//  поэтому сообщения формулируются так, чтобы их можно было показать в
//  системном логе, не думая о содержимом переписки.
//
//  Здесь же живёт локальный журнал диагностики приложения (NexusDiagnostics):
//  кольцевой буфер 2000 записей / 5 МБ / 7 суток, который переживает
//  перезапуск и показывается на скрытом экране «Диагностика» (тройной тап по
//  вкладке «Чаты»). Журнал Foundation-only: тот же файл компилируется в
//  NexusCore (iOS-приложение, NexusCallCore и Android/Skip), поэтому в нём нет
//  CryptoKit/SwiftUI/Combine и нет сетевых вызовов — только локальное
//  хранилище. Наружу ничего не отправляется.
//
//  Безопасность: в записи попадают только коды событий, разрешённые поля и
//  идентификаторы, хешированные SHA-256 (12 hex). Сырые ключи, конверты,
//  шифротекст, plaintext, токены и e-mail не принимаются по построению:
//  ключи полей — перечисление, а свободный текст санитизируется (управляющие
//  символы, JWT/длинный hex/base64/e-mail/bearer → [redacted]).
//

import Foundation
#if canImport(Dispatch)
import Dispatch
#endif

enum NexusLog {
    static func error(_ message: String) {
        #if canImport(Darwin)
        NSLog("[NEXUS] %@", message)
        #else
        // На Android NSLog нет, а stdout виден в `adb logcat`.
        print("[NEXUS] \(message)")
        #endif
    }

    /// Не-ошибочная диагностика (например, «VoIP-токен зарегистрирован»).
    /// Отдельный уровень нужен, чтобы успешную регистрацию не искали в логе
    /// среди ошибок.
    static func info(_ message: String) {
        #if canImport(Darwin)
        NSLog("[NEXUS] %@", message)
        #else
        print("[NEXUS] \(message)")
        #endif
    }
}

// MARK: - Уровень / категория / фильтр

/// Уровень записи журнала. «Ошибки» на экране — это ровно `error`.
enum NexusDiagnosticLevel: String, Codable, CaseIterable, Sendable {
    case info
    case warn
    case error

    var title: String {
        switch self {
        case .info: return "INFO"
        case .warn: return "WARN"
        case .error: return "ERROR"
        }
    }
}

/// Категория события. Экран фильтрует по ней (и по уровню для «Ошибки»).
enum NexusDiagnosticCategory: String, Codable, CaseIterable, Sendable {
    case call
    case e2ee
    case mls
    case message
    case delivery
    case network
    case session

    var title: String {
        switch self {
        case .call: return "Звонок"
        case .e2ee: return "E2EE"
        case .mls: return "MLS"
        case .message: return "Сообщение"
        case .delivery: return "Доставка"
        case .network: return "Сеть"
        case .session: return "Сессия"
        }
    }
}

/// Фильтры экрана «Диагностика». «Сеть» включает и события сессии: обрыв WS
/// и истёкшая сессия — это один и тот же класс «связь потеряна».
enum NexusDiagnosticFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case errors
    case calls
    case e2eeMLS
    case messages
    case deliveryRead
    case network

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "Все"
        case .errors: return "Ошибки"
        case .calls: return "Звонки"
        case .e2eeMLS: return "E2EE-MLS"
        case .messages: return "Сообщения"
        case .deliveryRead: return "Доставка-прочтение"
        case .network: return "Сеть"
        }
    }

    func matches(_ record: NexusDiagnosticRecord) -> Bool {
        switch self {
        case .all:
            return true
        case .errors:
            return record.level == .error
        case .calls:
            return record.category == .call
        case .e2eeMLS:
            return record.category == .e2ee || record.category == .mls
        case .messages:
            return record.category == .message
        case .deliveryRead:
            return record.category == .delivery
        case .network:
            return record.category == .network || record.category == .session
        }
    }
}

// MARK: - Поля записи

/// Разрешённые поля записи. Список — часть контракта: произвольный ключ
/// (например, `token`, `key`, `ciphertext`, `email`) записать нельзя.
enum NexusDiagnosticField: String, CaseIterable, Sendable {
    // Идентификаторы корреляции: значение хешируется SHA-256 (12 hex) до
    // записи, поэтому сырой id (и тем более секрет) в журнал не попадает.
    case callID = "call_id"
    case chatID = "chat_id"
    case groupID = "group_id"
    case messageID = "message_id"
    case clientMessageID = "client_msg_id"
    case peerID = "peer_id"
    case userID = "user_id"
    case deviceID = "device_id"
    case senderID = "sender_id"
    case actorID = "actor_id"
    case sessionID = "session_id"

    // Безопасные метаданные: только короткие перечисления/числа/классы причин.
    case role
    case direction
    case epoch
    case seq
    case chatSeq = "chat_seq"
    case eventSeq = "event_seq"
    case stage
    case phase
    case status
    case kind
    case sdk
    case sdkState = "sdk_state"
    case attempt
    case count
    case durationMS = "duration_ms"
    case httpStatus = "http_status"
    case errorClass = "error_class"
    case reason
    case transport
    case platform
    case appVersion = "app_version"
    case build
    case apiBase = "api_base"
    case wsState = "ws_state"
    case sessionState = "session_state"
    case gate
    case missing
    case retry
    case byteCount = "byte_count"
    case endpoint
    case stream
    case duplicate
    case replaced
    case restored
    case sender
    case receiver

    var isIdentifier: Bool {
        switch self {
        case .callID, .chatID, .groupID, .messageID, .clientMessageID,
             .peerID, .userID, .deviceID, .senderID, .actorID, .sessionID:
            return true
        default:
            return false
        }
    }
}

// MARK: - Коды событий

/// Код события. Константы ниже — замороженный словарь; `init` нужен только
/// для декодирования/совместимости, новые коды вводятся централизованно.
struct NexusDiagnosticCode: Hashable, Sendable {
    let rawValue: String
    let category: NexusDiagnosticCategory
    let defaultLevel: NexusDiagnosticLevel
    let title: String

    init(_ rawValue: String,
         category: NexusDiagnosticCategory,
         level: NexusDiagnosticLevel = .info,
         title: String) {
        self.rawValue = rawValue
        self.category = category
        self.defaultLevel = level
        self.title = title
    }
}

extension NexusDiagnosticCode {
    // MARK: Звонок

    static let callCreated = NexusDiagnosticCode("CALL_CREATED", category: .call, title: "Звонок создан")
    static let callInviteReceived = NexusDiagnosticCode("CALL_INVITE_RECEIVED", category: .call, title: "Входящий звонок получен")
    static let callAccepted = NexusDiagnosticCode("CALL_ACCEPTED", category: .call, title: "Звонок принят")
    static let callRejected = NexusDiagnosticCode("CALL_REJECTED", category: .call, title: "Звонок отклонён")
    static let callCancelled = NexusDiagnosticCode("CALL_CANCELLED", category: .call, title: "Звонок отменён")
    static let callEnded = NexusDiagnosticCode("CALL_ENDED", category: .call, title: "Звонок завершён")
    static let callFailed = NexusDiagnosticCode("CALL_FAILED", category: .call, level: .error, title: "Ошибка звонка")
    static let callTimeout = NexusDiagnosticCode("CALL_TIMEOUT", category: .call, level: .warn, title: "Звонок не отвечен")
    static let livekitConnectStarted = NexusDiagnosticCode("LIVEKIT_CONNECT_STARTED", category: .call, title: "Подключение LiveKit начато")
    static let livekitConnected = NexusDiagnosticCode("LIVEKIT_CONNECTED", category: .call, title: "LiveKit подключён")
    static let livekitConnectFailed = NexusDiagnosticCode("LIVEKIT_CONNECT_FAILED", category: .call, level: .error, title: "Ошибка подключения LiveKit")
    static let livekitDisconnected = NexusDiagnosticCode("LIVEKIT_DISCONNECTED", category: .call, level: .warn, title: "LiveKit отключён")
    static let livekitE2EEStateOK = NexusDiagnosticCode("LIVEKIT_E2EE_STATE_OK", category: .call, title: "LiveKit E2EE активен")
    static let livekitE2EEStateInactive = NexusDiagnosticCode("LIVEKIT_E2EE_STATE_INACTIVE", category: .call, level: .warn, title: "LiveKit E2EE неактивен")
    static let livekitE2EEStateFailed = NexusDiagnosticCode("LIVEKIT_E2EE_STATE_FAILED", category: .call, level: .error, title: "Ошибка LiveKit E2EE")
    static let e2eeGateOpened = NexusDiagnosticCode("E2EE_GATE_OPENED", category: .call, title: "E2EE-гейт открыт")
    static let e2eeGateClosed = NexusDiagnosticCode("E2EE_GATE_CLOSED", category: .call, level: .warn, title: "E2EE-гейт закрыт")
    static let e2eeHandshakeTimeout = NexusDiagnosticCode("E2EE_HANDSHAKE_TIMEOUT", category: .call, level: .error, title: "Таймаут E2EE handshake")
    static let e2eeRotationStarted = NexusDiagnosticCode("E2EE_ROTATION_STARTED", category: .e2ee, title: "Ротация ключа начата")
    static let e2eeRotationApplied = NexusDiagnosticCode("E2EE_ROTATION_APPLIED", category: .e2ee, title: "Ротация ключа применена")
    static let e2eeRotationFailed = NexusDiagnosticCode("E2EE_ROTATION_FAILED", category: .e2ee, level: .error, title: "Ошибка ротации ключа")
    static let e2eeRotationTimedOut = NexusDiagnosticCode("E2EE_ROTATION_TIMED_OUT", category: .e2ee, level: .error, title: "Таймаут ротации ключа")
    static let callServiceAttached = NexusDiagnosticCode("CALL_SERVICE_ATTACHED", category: .call, title: "Сервис звонков подключён")
    static let callServiceDetached = NexusDiagnosticCode("CALL_SERVICE_DETACHED", category: .call, title: "Сервис звонков отключён")
    static let callHandlerInstalled = NexusDiagnosticCode("CALL_HANDLER_INSTALLED", category: .call, title: "Обработчик NXEK установлен")
    static let callHandlerUninstalled = NexusDiagnosticCode("CALL_HANDLER_UNINSTALLED", category: .call, title: "Обработчик NXEK снят")

    // MARK: E2EE / NXEK

    static let mlsCallKeyExported = NexusDiagnosticCode("MLS_CALL_KEY_EXPORTED", category: .e2ee, title: "Ключ звонка выведен")
    static let mlsCallKeyExportFailed = NexusDiagnosticCode("MLS_CALL_KEY_EXPORT_FAILED", category: .e2ee, level: .error, title: "Ключ звонка не выведен")
    static let e2eeKeyUnavailable = NexusDiagnosticCode("E2EE_KEY_UNAVAILABLE", category: .e2ee, level: .error, title: "Ключ E2EE недоступен")
    static let nxekEncryptStarted = NexusDiagnosticCode("NXEK_ENCRYPT_STARTED", category: .e2ee, title: "Шифрование NXEK начато")
    static let nxekCiphertextCreated = NexusDiagnosticCode("NXEK_CIPHERTEXT_CREATED", category: .e2ee, title: "Шифротекст NXEK создан")
    static let nxekSendStarted = NexusDiagnosticCode("NXEK_SEND_STARTED", category: .e2ee, title: "Отправка NXEK начата")
    static let nxekServerAccepted = NexusDiagnosticCode("NXEK_SERVER_ACCEPTED", category: .e2ee, title: "Сервер принял NXEK")
    static let nxekSendFailed = NexusDiagnosticCode("NXEK_SEND_FAILED", category: .e2ee, level: .error, title: "NXEK не отправлен")
    static let nxekDeliveryReceived = NexusDiagnosticCode("NXEK_DELIVERY_RECEIVED", category: .e2ee, title: "NXEK доставлен")
    static let nxekParsed = NexusDiagnosticCode("NXEK_PARSED", category: .e2ee, title: "NXEK разобран")
    static let nxekHandlerCalled = NexusDiagnosticCode("NXEK_HANDLER_CALLED", category: .e2ee, title: "Обработчик NXEK вызван")
    static let nxekPeerVerified = NexusDiagnosticCode("NXEK_PEER_VERIFIED", category: .e2ee, title: "Ключ собеседника подтверждён")
    static let nxekPeerRejected = NexusDiagnosticCode("NXEK_PEER_REJECTED", category: .e2ee, level: .warn, title: "NXEK собеседника отклонён")
    static let nxekEarlyQueued = NexusDiagnosticCode("NXEK_EARLY_QUEUED", category: .e2ee, title: "NXEK в ранней очереди")
    static let nxekEarlyDrained = NexusDiagnosticCode("NXEK_EARLY_DRAINED", category: .e2ee, title: "Ранняя очередь NXEK обработана")
    static let nxekEarlyExpired = NexusDiagnosticCode("NXEK_EARLY_EXPIRED", category: .e2ee, level: .warn, title: "NXEK в ранней очереди истёк")
    static let nxekResendSuppressed = NexusDiagnosticCode("NXEK_RESEND_SUPPRESSED", category: .e2ee, level: .warn, title: "Повтор NXEK подавлен")

    // MARK: MLS

    static let mlsEncryptStarted = NexusDiagnosticCode("MLS_ENCRYPT_STARTED", category: .mls, title: "Шифрование MLS начато")
    static let mlsEncryptSuccess = NexusDiagnosticCode("MLS_ENCRYPT_SUCCESS", category: .mls, title: "Шифрование MLS успешно")
    static let mlsEncryptFailed = NexusDiagnosticCode("MLS_ENCRYPT_FAILED", category: .mls, level: .warn, title: "Ошибка шифрования MLS")
    static let mlsDecryptStarted = NexusDiagnosticCode("MLS_DECRYPT_STARTED", category: .mls, title: "Расшифровка MLS начата")
    static let mlsDecryptSuccess = NexusDiagnosticCode("MLS_DECRYPT_SUCCESS", category: .mls, title: "Расшифровка MLS успешна")
    static let mlsDecryptFailed = NexusDiagnosticCode("MLS_DECRYPT_FAILED", category: .mls, level: .warn, title: "Ошибка расшифровки MLS")
    static let mlsGroupCreated = NexusDiagnosticCode("MLS_GROUP_CREATED", category: .mls, title: "MLS-группа создана")
    static let mlsGroupJoined = NexusDiagnosticCode("MLS_GROUP_JOINED", category: .mls, title: "Вход в MLS-группу")
    static let mlsJoined = NexusDiagnosticCode("MLS_JOINED", category: .mls, title: "Вход в MLS-группу")
    static let mlsCommitApplied = NexusDiagnosticCode("MLS_COMMIT_APPLIED", category: .mls, title: "MLS commit применён")
    static let mlsCommitFailed = NexusDiagnosticCode("MLS_COMMIT_FAILED", category: .mls, level: .warn, title: "MLS commit не применён")
    static let mlsEpochChanged = NexusDiagnosticCode("MLS_EPOCH_CHANGED", category: .mls, title: "Смена эпохи MLS")

    // MARK: Сообщения

    static let chatCreated = NexusDiagnosticCode("CHAT_CREATED", category: .message, title: "Чат создан")
    static let chatDraftOpened = NexusDiagnosticCode("CHAT_DRAFT_OPENED", category: .message, title: "Черновик чата открыт")
    static let directChatCreated = NexusDiagnosticCode("DIRECT_CHAT_CREATED", category: .message, title: "Личный чат создан")
    static let messageSendStarted = NexusDiagnosticCode("MESSAGE_SEND_STARTED", category: .message, title: "Отправка сообщения начата")
    static let messageServerAccepted = NexusDiagnosticCode("MESSAGE_SERVER_ACCEPTED", category: .message, title: "Сервер принял сообщение")
    static let messageSendFailed = NexusDiagnosticCode("MESSAGE_SEND_FAILED", category: .message, level: .error, title: "Сообщение не отправлено")
    static let messageSendRetry = NexusDiagnosticCode("MESSAGE_SEND_RETRY", category: .message, level: .warn, title: "Повтор отправки сообщения")
    static let messageDeliveryReceived = NexusDiagnosticCode("MESSAGE_DELIVERY_RECEIVED", category: .message, title: "Сообщение доставлено на устройство")
    static let messageReceived = NexusDiagnosticCode("MESSAGE_RECEIVED", category: .message, title: "Сообщение расшифровано")
    static let messageUnresolved = NexusDiagnosticCode("MESSAGE_UNRESOLVED", category: .message, level: .warn, title: "Сообщение не расшифровано")
    static let messageHistoryMerged = NexusDiagnosticCode("MESSAGE_HISTORY_MERGED", category: .message, title: "История сообщений обновлена")
    static let messageDuplicateIgnored = NexusDiagnosticCode("MESSAGE_DUPLICATE_IGNORED", category: .message, title: "Дубликат сообщения проигнорирован")

    // MARK: Доставка / прочтение

    static let readReceiptSent = NexusDiagnosticCode("READ_RECEIPT_SENT", category: .delivery, title: "Отметка о прочтении отправлена")
    static let readReceiptReceived = NexusDiagnosticCode("READ_RECEIPT_RECEIVED", category: .delivery, title: "Отметка о прочтении получена")
    static let deliveryReceiptReceived = NexusDiagnosticCode("DELIVERY_RECEIPT_RECEIVED", category: .delivery, title: "Подтверждение доставки получено")

    // MARK: Сеть

    static let wsConnecting = NexusDiagnosticCode("WS_CONNECTING", category: .network, title: "WS подключается")
    static let wsConnected = NexusDiagnosticCode("WS_CONNECTED", category: .network, title: "WS подключён")
    static let wsDisconnected = NexusDiagnosticCode("WS_DISCONNECTED", category: .network, level: .warn, title: "WS отключён")
    static let wsReconnectScheduled = NexusDiagnosticCode("WS_RECONNECT_SCHEDULED", category: .network, level: .warn, title: "Переподключение WS запланировано")
    static let wsTicketFailed = NexusDiagnosticCode("WS_TICKET_FAILED", category: .network, level: .error, title: "Не получен WS-тикет")
    static let wsEventReceived = NexusDiagnosticCode("WS_EVENT_RECEIVED", category: .network, title: "WS-событие получено")
    static let wsEventAcked = NexusDiagnosticCode("WS_EVENT_ACKED", category: .network, title: "WS-событие подтверждено")
    static let wsEventRetry = NexusDiagnosticCode("WS_EVENT_RETRY", category: .network, level: .warn, title: "WS-событие будет повторено")
    static let wsEventDropped = NexusDiagnosticCode("WS_EVENT_DROPPED", category: .network, level: .warn, title: "WS-событие отброшено")
    static let wsEventDuplicate = NexusDiagnosticCode("WS_EVENT_DUPLICATE", category: .network, title: "Дубликат WS-события")
    static let networkRequestFailed = NexusDiagnosticCode("NETWORK_REQUEST_FAILED", category: .network, level: .error, title: "Сетевой запрос не выполнен")

    // MARK: Сессия

    static let sessionSignedIn = NexusDiagnosticCode("SESSION_SIGNED_IN", category: .session, title: "Вход выполнен")
    static let sessionRestored = NexusDiagnosticCode("SESSION_RESTORED", category: .session, title: "Сессия восстановлена")
    static let sessionSignedOut = NexusDiagnosticCode("SESSION_SIGNED_OUT", category: .session, title: "Выход выполнен")
    static let sessionExpired = NexusDiagnosticCode("SESSION_EXPIRED", category: .session, level: .warn, title: "Сессия истекла")
    static let sessionOffline = NexusDiagnosticCode("SESSION_OFFLINE", category: .session, level: .warn, title: "Офлайн-режим")
}

// MARK: - Запись

/// Одна строка журнала. `fields` уже содержит только разрешённые ключи:
/// идентификаторы — хешированные, свободный текст — санитизированный.
struct NexusDiagnosticRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let time: Date
    let level: NexusDiagnosticLevel
    let category: NexusDiagnosticCategory
    let code: String
    let title: String
    let result: String
    let fields: [String: String]

    /// Значение поля по разрешённому ключу (для UI/тестов).
    func value(_ field: NexusDiagnosticField) -> String? {
        fields[field.rawValue]
    }
}

/// Сконфигурированные приложением сведения (версия/сборка/платформа/API).
struct NexusDiagnosticsInfo: Codable, Equatable, Sendable {
    var appVersion: String = ""
    var build: String = ""
    var platform: String = ""
    var apiBase: String = ""
}

/// Снимок для карточки статуса. Строковые состояния — стабильные токены,
/// экран сам переводит их на русский.
struct NexusDiagnosticsStatus: Equatable, Sendable {
    var appVersion: String = ""
    var build: String = ""
    var platform: String = ""
    var apiBase: String = ""
    var wsState: String = "unknown"
    var sessionState: String = "unknown"
    var lastError: String?
    var lastCallShortID: String?
    var lastMLSEpoch: String?
    var e2eeState: String = "unknown"
    var lastHandshakeStage: String?
}

// MARK: - Хранилище (кольцевой буфер + персистентность)

/// Локальное хранилище журнала. Потокобезопасно (NSLock): `record` можно
/// звать из любого потока — события звонка, realtime и MLS приходят из разных
/// мест. Наружу ничего не отправляет; файл лежит в приватном каталоге
/// приложения (`NexusPaths.appDirectory()/diagnostics.json`).
final class NexusDiagnosticsStore: @unchecked Sendable {
    /// Предел числа записей.
    static let maxRecords = 2000
    /// Предел суммарного размера записей (JSON-байты).
    static let maxBytes = 5 * 1024 * 1024
    /// Предел возраста записи.
    static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    /// Имя файла по умолчанию.
    static let defaultFileName = "diagnostics.json"

    private struct StoredEnvelope: Codable {
        var version: Int
        var appInfo: NexusDiagnosticsInfo
        var events: [NexusDiagnosticRecord]
    }

    private let lock = NSLock()
    private let fileURL: URL?
    private let now: () -> Date
    private let persistQueue: DispatchQueue

    /// Записи в хронологическом порядке (старые → новые).
    private var entries: [NexusDiagnosticRecord] = []
    /// Размер каждой записи в JSON-байтах (параллельно `entries`).
    private var recordSizes: [Int] = []
    private var totalBytes = 0
    private var appInfo = NexusDiagnosticsInfo()
    private var loaded = false
    private var dirty = false
    /// Отложенная запись уже поставлена в очередь: серия событий подряд
    /// схлопывается в одну запись файла, а не переписывает весь буфер на
    /// каждое событие.
    private var persistScheduled = false

    /// `fileURL == nil` — память без диска (юнит-тесты). `now` вынесен в
    /// параметр, чтобы проверять 7-суточное вытеснение без ожидания.
    init(fileURL: URL?, now: @escaping () -> Date = { Date() }) {
        self.fileURL = fileURL
        self.now = now
        self.persistQueue = DispatchQueue(label: "nexus.diagnostics.persist", qos: .utility)
    }

    // MARK: Запись

    /// Добавляет запись. Возвращает её же (хешированные/санитизированные
    /// поля) — удобно для тестов. Никогда не бросает.
    @discardableResult
    func record(_ code: NexusDiagnosticCode,
                result: String = "ok",
                fields: [NexusDiagnosticField: String] = [:],
                level: NexusDiagnosticLevel? = nil,
                category: NexusDiagnosticCategory? = nil) -> NexusDiagnosticRecord {
        let time = now()
        let resolvedLevel = level ?? code.defaultLevel
        let rawResult = result.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedResult: String
        if rawResult.isEmpty {
            resolvedResult = resolvedLevel == .error ? "failed" : "ok"
        } else if rawResult == "ok", resolvedLevel == .error {
            // Ошибочный код без явного результата не врёт «ok».
            resolvedResult = "failed"
        } else {
            resolvedResult = rawResult
        }
        let cleanResult = Self.sanitizeText(resolvedResult, maxLength: 80)
        let record = NexusDiagnosticRecord(
            id: UUID().uuidString.lowercased(),
            time: time,
            level: resolvedLevel,
            category: category ?? code.category,
            code: code.rawValue,
            title: code.title,
            result: cleanResult.isEmpty ? (resolvedLevel == .error ? "failed" : "ok") : cleanResult,
            fields: Self.normalizedFields(fields))
        let size = Self.encodedSize(record)

        lock.lock()
        ensureLoadedLocked()
        pruneExpiredLocked(now: time)
        entries.append(record)
        recordSizes.append(size)
        totalBytes += size
        trimToLimitsLocked()
        dirty = true
        lock.unlock()
        schedulePersist()
        return record
    }

    // MARK: Чтение

    /// Записи от новых к старым с учётом фильтра и поиска.
    func records(filter: NexusDiagnosticFilter = .all, search: String = "") -> [NexusDiagnosticRecord] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        ensureLoadedLocked()
        pruneExpiredLocked(now: now())
        let snapshot = entries
        lock.unlock()

        var out = snapshot.reversed().filter { filter.matches($0) }
        if !query.isEmpty {
            out = out.filter { record in
                if record.code.lowercased().contains(query) { return true }
                if record.title.lowercased().contains(query) { return true }
                if record.result.lowercased().contains(query) { return true }
                if record.category.rawValue.contains(query) { return true }
                return record.fields.contains { key, value in
                    key.lowercased().contains(query) || value.lowercased().contains(query)
                }
            }
        }
        return out
    }

    /// Сколько записей данного кода; опционально — только для конкретного
    /// (хешируемого) идентификатора и не старше `since`. Нужно слою звонка:
    /// таймаут handshake показывает, дошёл ли NXEK до messaging-слоя.
    func count(_ code: NexusDiagnosticCode,
               idField: NexusDiagnosticField? = nil,
               idValue: String? = nil,
               since: Date? = nil) -> Int {
        let hashed = idValue.map { Self.hashID($0) } ?? ""
        let key = idField?.rawValue
        lock.lock()
        ensureLoadedLocked()
        pruneExpiredLocked(now: now())
        let snapshot = entries
        lock.unlock()
        var result = 0
        for record in snapshot {
            guard record.code == code.rawValue else { continue }
            if let since, record.time < since { continue }
            if let key, !hashed.isEmpty, record.fields[key] != hashed { continue }
            result += 1
        }
        return result
    }

    /// Снимок для карточки статуса (последние ошибка/звонок/эпоха/этап,
    /// состояние WS/сессии/E2EE).
    func status() -> NexusDiagnosticsStatus {
        lock.lock()
        ensureLoadedLocked()
        pruneExpiredLocked(now: now())
        let snapshot = entries
        let info = appInfo
        lock.unlock()

        var status = NexusDiagnosticsStatus()
        status.appVersion = info.appVersion
        status.build = info.build
        status.platform = info.platform
        status.apiBase = info.apiBase

        for record in snapshot.reversed() {
            if status.lastError == nil, record.level == .error {
                status.lastError = record.result.isEmpty || record.result == "ok"
                    ? record.code : "\(record.code): \(record.result)"
            }
            if status.lastCallShortID == nil,
               let value = record.fields[NexusDiagnosticField.callID.rawValue], !value.isEmpty {
                status.lastCallShortID = String(value.prefix(8))
            }
            if status.lastMLSEpoch == nil,
               let value = record.fields[NexusDiagnosticField.epoch.rawValue], !value.isEmpty {
                status.lastMLSEpoch = value
            }
            if status.lastHandshakeStage == nil, Self.isHandshakeCode(record.code) {
                status.lastHandshakeStage = record.code
            }
            if status.wsState == "unknown" {
                if record.code == NexusDiagnosticCode.wsConnected.rawValue {
                    status.wsState = "connected"
                } else if record.code == NexusDiagnosticCode.wsConnecting.rawValue {
                    status.wsState = "connecting"
                } else if record.code == NexusDiagnosticCode.wsDisconnected.rawValue {
                    status.wsState = "disconnected"
                } else if record.code == NexusDiagnosticCode.wsReconnectScheduled.rawValue {
                    status.wsState = "reconnecting"
                } else if record.code == NexusDiagnosticCode.wsTicketFailed.rawValue {
                    status.wsState = "error"
                }
            }
            if status.sessionState == "unknown" {
                if record.code == NexusDiagnosticCode.sessionSignedIn.rawValue
                    || record.code == NexusDiagnosticCode.sessionRestored.rawValue {
                    status.sessionState = "signedIn"
                } else if record.code == NexusDiagnosticCode.sessionSignedOut.rawValue {
                    status.sessionState = "signedOut"
                } else if record.code == NexusDiagnosticCode.sessionExpired.rawValue {
                    status.sessionState = "expired"
                } else if record.code == NexusDiagnosticCode.sessionOffline.rawValue {
                    status.sessionState = "offline"
                }
            }
            if status.e2eeState == "unknown" {
                switch record.code {
                case NexusDiagnosticCode.e2eeGateOpened.rawValue:
                    status.e2eeState = "gate_open"
                case NexusDiagnosticCode.e2eeGateClosed.rawValue:
                    status.e2eeState = "gate_closed"
                case NexusDiagnosticCode.nxekPeerVerified.rawValue:
                    status.e2eeState = "peer_verified"
                case NexusDiagnosticCode.livekitE2EEStateOK.rawValue:
                    status.e2eeState = "sdk_ok"
                case NexusDiagnosticCode.livekitE2EEStateFailed.rawValue:
                    status.e2eeState = "sdk_failed"
                case NexusDiagnosticCode.livekitE2EEStateInactive.rawValue:
                    status.e2eeState = "sdk_inactive"
                case NexusDiagnosticCode.e2eeHandshakeTimeout.rawValue:
                    status.e2eeState = "timed_out"
                case NexusDiagnosticCode.e2eeKeyUnavailable.rawValue:
                    status.e2eeState = "key_unavailable"
                case NexusDiagnosticCode.mlsCallKeyExported.rawValue:
                    status.e2eeState = "key_exported"
                case NexusDiagnosticCode.mlsCallKeyExportFailed.rawValue:
                    status.e2eeState = "key_export_failed"
                case NexusDiagnosticCode.e2eeRotationStarted.rawValue:
                    status.e2eeState = "rotating"
                case NexusDiagnosticCode.e2eeRotationApplied.rawValue:
                    status.e2eeState = "rotated"
                case NexusDiagnosticCode.e2eeRotationFailed.rawValue,
                     NexusDiagnosticCode.e2eeRotationTimedOut.rawValue:
                    status.e2eeState = "rotation_failed"
                case NexusDiagnosticCode.nxekPeerRejected.rawValue:
                    status.e2eeState = "peer_rejected"
                case NexusDiagnosticCode.nxekSendFailed.rawValue:
                    status.e2eeState = "send_failed"
                default:
                    break
                }
            }
            if status.lastError != nil, status.lastCallShortID != nil,
               status.lastMLSEpoch != nil, status.lastHandshakeStage != nil,
               status.wsState != "unknown", status.sessionState != "unknown",
               status.e2eeState != "unknown" {
                break
            }
        }
        return status
    }

    // MARK: Обслуживание

    /// Обновляет сведения о сборке. Пустые значения не затирают прежние —
    /// экран может открыться до того, как приложение сообщит версию.
    func configure(appVersion: String = "", build: String = "", platform: String = "", apiBase: String = "") {
        let cleanVersion = Self.sanitizeText(appVersion, maxLength: 32)
        let cleanBuild = Self.sanitizeText(build, maxLength: 32)
        let cleanPlatform = Self.sanitizeText(platform, maxLength: 32)
        let cleanAPI = Self.cleanAPIBase(apiBase)
        lock.lock()
        ensureLoadedLocked()
        var changed = false
        if !cleanVersion.isEmpty, appInfo.appVersion != cleanVersion { appInfo.appVersion = cleanVersion; changed = true }
        if !cleanBuild.isEmpty, appInfo.build != cleanBuild { appInfo.build = cleanBuild; changed = true }
        if !cleanPlatform.isEmpty, appInfo.platform != cleanPlatform { appInfo.platform = cleanPlatform; changed = true }
        if !cleanAPI.isEmpty, appInfo.apiBase != cleanAPI { appInfo.apiBase = cleanAPI; changed = true }
        if changed { dirty = true }
        lock.unlock()
        if changed { schedulePersist() }
    }

    /// Очищает журнал (подтверждение — на экране). Сведения о сборке
    /// остаются. Запись на диск синхронная: после возврата очистка переживёт
    /// перезапуск.
    func clear() {
        lock.lock()
        ensureLoadedLocked()
        entries.removeAll()
        recordSizes.removeAll()
        totalBytes = 0
        dirty = true
        lock.unlock()
        persistQueue.sync { self.persistNow() }
    }

    /// Дождаться записи на диск (тесты, экспорт перед шарингом).
    func flush() {
        persistQueue.sync { self.persistNow() }
    }

    /// Перечитать файл (тесты перезапуска). Память заменяется содержимым
    /// диска; битый/отсутствующий файл даёт пустой журнал.
    func reload() {
        lock.lock()
        loaded = false
        entries.removeAll()
        recordSizes.removeAll()
        totalBytes = 0
        appInfo = NexusDiagnosticsInfo()
        ensureLoadedLocked()
        lock.unlock()
    }

    /// Текст для «Копировать»/«Экспорт»: шапка статуса + все записи (новые
    /// сверху), только безопасные поля. Ничего не отправляет.
    func exportText() -> String {
        let snapshot = records(filter: .all)
        let summary = self.status()
        var lines: [String] = []
        lines.append("NEXUS diagnostics export v1")
        lines.append("generated: \(Self.utcStamp(now()))")
        lines.append("app: \(Self.display(summary.appVersion)) (\(Self.display(summary.build))) · \(Self.display(summary.platform)) · \(Self.display(summary.apiBase))")
        lines.append("ws: \(summary.wsState) · session: \(summary.sessionState) · e2ee: \(summary.e2eeState)")
        lines.append("last_call: \(summary.lastCallShortID ?? "—") · mls_epoch: \(summary.lastMLSEpoch ?? "—") · handshake: \(summary.lastHandshakeStage ?? "—")")
        lines.append("last_error: \(summary.lastError ?? "—")")
        lines.append("---")
        for record in snapshot {
            let fields = record.fields.keys.sorted().map { key in
                "\(key)=\(record.fields[key] ?? "")"
            }.joined(separator: " | ")
            var line = "[\(Self.utcStamp(record.time))] \(record.level.title) \(record.category.rawValue) \(record.code) — \(record.title) | result=\(record.result)"
            if !fields.isEmpty { line += " | \(fields)" }
            lines.append(line)
        }
        lines.append("---")
        lines.append("records: \(snapshot.count)")
        return lines.joined(separator: "\n")
    }

    /// Размер файла/памяти в байтах (диагностика и тесты).
    var storedByteCount: Int {
        lock.lock()
        ensureLoadedLocked()
        let value = totalBytes
        lock.unlock()
        return value
    }

    /// Текущее число записей (для тестов; без фильтра).
    var totalCount: Int {
        lock.lock()
        ensureLoadedLocked()
        pruneExpiredLocked(now: now())
        let value = entries.count
        lock.unlock()
        return value
    }

    // MARK: Внутреннее: загрузка/лимиты/персистентность

    private func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard let fileURL else { return }
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return }
        guard let envelope = try? JSONDecoder().decode(StoredEnvelope.self, from: data),
              envelope.version == 1 else { return }
        appInfo = envelope.appInfo
        let cutoff = now().addingTimeInterval(-Self.maxAge)
        var kept: [NexusDiagnosticRecord] = []
        var keptSizes: [Int] = []
        var total = 0
        for record in envelope.events where record.time >= cutoff {
            let size = Self.encodedSize(record)
            kept.append(record)
            keptSizes.append(size)
            total += size
        }
        entries = kept
        recordSizes = keptSizes
        totalBytes = total
        trimToLimitsLocked()
    }

    private func pruneExpiredLocked(now: Date) {
        guard let first = entries.first else { return }
        let cutoff = now.addingTimeInterval(-Self.maxAge)
        if first.time >= cutoff { return }
        var kept: [NexusDiagnosticRecord] = []
        var keptSizes: [Int] = []
        var total = 0
        for (index, record) in entries.enumerated() where record.time >= cutoff {
            let size = index < recordSizes.count ? recordSizes[index] : Self.encodedSize(record)
            kept.append(record)
            keptSizes.append(size)
            total += size
        }
        entries = kept
        recordSizes = keptSizes
        totalBytes = total
    }

    private func trimToLimitsLocked() {
        while entries.count > Self.maxRecords || totalBytes > Self.maxBytes {
            guard !entries.isEmpty else { break }
            let removed = recordSizes.isEmpty ? 0 : recordSizes.removeFirst()
            entries.removeFirst()
            totalBytes = max(0, totalBytes - removed)
        }
    }

    private func schedulePersist() {
        lock.lock()
        if persistScheduled {
            lock.unlock()
            return
        }
        persistScheduled = true
        lock.unlock()
        // Небольшая задержка склеивает всплеск событий (например, серию
        // сообщений или этапов handshake) в одну запись на диск.
        persistQueue.asyncAfter(deadline: DispatchTime.now() + DispatchTimeInterval.milliseconds(40)) { [weak self] in
            self?.persistIfNeeded()
        }
    }

    private func persistIfNeeded() {
        lock.lock()
        persistScheduled = false
        guard dirty, loaded else {
            lock.unlock()
            return
        }
        dirty = false
        let envelope = StoredEnvelope(version: 1, appInfo: appInfo, events: entries)
        let url = fileURL
        lock.unlock()
        Self.write(envelope, to: url)
    }

    private func persistNow() {
        lock.lock()
        persistScheduled = false
        ensureLoadedLocked()
        dirty = false
        let envelope = StoredEnvelope(version: 1, appInfo: appInfo, events: entries)
        let url = fileURL
        lock.unlock()
        Self.write(envelope, to: url)
    }

    private static func write(_ envelope: StoredEnvelope, to url: URL?) {
        guard let url else { return }
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Внутреннее: санитизация и хеширование

    /// SHA-256 идентификатора, первые 12 hex. Пустая строка → пусто.
    static func hashID(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let digest = NexusDiagnosticSHA256.digest(Array(trimmed.utf8))
        return String(Self.hexString(digest).prefix(12))
    }

    static func hexString(_ bytes: [UInt8]) -> String {
        let digits: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7",
                                   "8", "9", "a", "b", "c", "d", "e", "f"]
        var out = ""
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return out
    }

    /// Санитизация свободного текста: управляющие символы вырезаются,
    /// пробелы схлопываются, секретные шаблоны заменяются на [redacted],
    /// длина ограничена. Секретные шаблоны проверяются ДО обрезки, чтобы
    /// длинный hex не проскочил укороченным.
    static func sanitizeText(_ raw: String, maxLength: Int = 160) -> String {
        guard !raw.isEmpty else { return "" }
        if containsSecretPattern(raw) { return "[redacted]" }
        var cleaned = ""
        var lastWasSpace = false
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            if value == 9 || value == 10 || value == 13 || value == 32 {
                if !lastWasSpace, !cleaned.isEmpty { cleaned.append(" ") }
                lastWasSpace = true
            } else if value >= 32 && value != 127 {
                cleaned.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        while cleaned.hasSuffix(" ") { cleaned.removeLast() }
        if cleaned.count > maxLength {
            cleaned = String(cleaned.prefix(maxLength)) + "…"
        }
        return cleaned
    }

    /// Похоже ли значение на секрет: JWT, длинный hex/base64, e-mail, bearer
    /// или query-параметр с токеном. Консервативно: лучше перестраховаться.
    private static func containsSecretPattern(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("bearer ") { return true }
        for marker in ["token=", "ticket=", "secret=", "password=", "access_token=",
                       "refresh_token=", "api_key=", "apikey=", "authorization:"] {
            if lower.contains(marker) { return true }
        }
        let separators = CharacterSet(charactersIn: " \t\r\n|,;\"'()[]{}<>")
        let tokens = text.components(separatedBy: separators)
        for token in tokens where !token.isEmpty {
            // E-mail: есть @ и точка в домене (не @username).
            if let at = token.firstIndex(of: "@"), at != token.startIndex {
                let domain = token[token.index(after: at)...]
                if domain.contains("."), !domain.hasPrefix(".") { return true }
            }
            // JWT: три сегмента через точку.
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count == 3, parts.allSatisfy({ $0.count >= 8 }),
               token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }) {
                return true
            }
            var hexRun = 0
            var base64Run = 0
            for char in token {
                if char.isHexDigit {
                    hexRun += 1
                } else {
                    hexRun = 0
                }
                if char.isLetter || char.isNumber || char == "+" || char == "/"
                    || char == "=" || char == "-" || char == "_" {
                    base64Run += 1
                } else {
                    base64Run = 0
                }
                if hexRun >= 32 || base64Run >= 40 { return true }
            }
        }
        return false
    }

    /// Поля записи: идентификаторы хешируются, остальное санитизируется;
    /// пустые значения не пишутся.
    static func normalizedFields(_ fields: [NexusDiagnosticField: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (field, value) in fields {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if field.isIdentifier {
                let hashed = hashID(trimmed)
                if !hashed.isEmpty { out[field.rawValue] = hashed }
            } else {
                let clean = sanitizeText(trimmed)
                if !clean.isEmpty { out[field.rawValue] = clean }
            }
        }
        return out
    }

    private static func cleanAPIBase(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Из URL API убираем query/fragment/userinfo: там не должно быть
        // секретов, но и хранить их в журнале незачем.
        if var components = URLComponents(string: trimmed) {
            components.query = nil
            components.fragment = nil
            components.user = nil
            components.password = nil
            if let cleaned = components.string, !cleaned.isEmpty {
                return sanitizeText(cleaned, maxLength: 120)
            }
        }
        return sanitizeText(trimmed, maxLength: 120)
    }

    private static func isHandshakeCode(_ code: String) -> Bool {
        code.hasPrefix("NXEK_") || code.hasPrefix("E2EE_")
            || code.hasPrefix("LIVEKIT_E2EE_") || code.hasPrefix("MLS_CALL_KEY_")
            || code.hasPrefix("CALL_HANDLER_")
    }

    private static func encodedSize(_ record: NexusDiagnosticRecord) -> Int {
        (try? JSONEncoder().encode(record).count) ?? 256
    }

    private static func display(_ value: String) -> String {
        value.isEmpty ? "—" : value
    }

    private static func utcStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: date)
    }
}

// MARK: - Публичный фасад

/// Единая точка вызова для приложения и обоих ядер: `NexusDiagnostics.record`.
/// Потокобезопасно, синхронно, не бросает; сетевых вызовов нет.
enum NexusDiagnostics {
    static let storageFileName = NexusDiagnosticsStore.defaultFileName

    static let shared = NexusDiagnosticsStore(fileURL: NexusDiagnostics.defaultStorageURL(),
                                              now: { Date() })

    /// Файл журнала в приватном каталоге приложения (nil — каталог недоступен).
    static func defaultStorageURL() -> URL? {
        guard let directory = try? NexusPaths.appDirectory() else { return nil }
        return directory.appendingPathComponent(storageFileName)
    }

    @discardableResult
    static func record(_ code: NexusDiagnosticCode,
                       result: String = "ok",
                       fields: [NexusDiagnosticField: String] = [:],
                       level: NexusDiagnosticLevel? = nil,
                       category: NexusDiagnosticCategory? = nil) -> NexusDiagnosticRecord {
        shared.record(code, result: result, fields: fields, level: level, category: category)
    }

    static func info(_ code: NexusDiagnosticCode,
                     result: String = "ok",
                     fields: [NexusDiagnosticField: String] = [:]) {
        shared.record(code, result: result, fields: fields, level: .info)
    }

    static func warn(_ code: NexusDiagnosticCode,
                     result: String = "ok",
                     fields: [NexusDiagnosticField: String] = [:]) {
        shared.record(code, result: result, fields: fields, level: .warn)
    }

    static func error(_ code: NexusDiagnosticCode,
                      result: String = "failed",
                      fields: [NexusDiagnosticField: String] = [:]) {
        shared.record(code, result: result, fields: fields, level: .error)
    }

    static func records(filter: NexusDiagnosticFilter = .all,
                        search: String = "") -> [NexusDiagnosticRecord] {
        shared.records(filter: filter, search: search)
    }

    static func count(_ code: NexusDiagnosticCode,
                      idField: NexusDiagnosticField? = nil,
                      idValue: String? = nil,
                      since: Date? = nil) -> Int {
        shared.count(code, idField: idField, idValue: idValue, since: since)
    }

    static func status() -> NexusDiagnosticsStatus {
        shared.status()
    }

    static func configure(appVersion: String = "",
                          build: String = "",
                          platform: String = "",
                          apiBase: String = "") {
        shared.configure(appVersion: appVersion, build: build,
                         platform: platform, apiBase: apiBase)
    }

    static func clear() {
        shared.clear()
    }

    static func flush() {
        shared.flush()
    }

    static func exportText() -> String {
        shared.exportText()
    }

    /// SHA-256 (12 hex) — для UI/тестов и корреляции.
    static func hashID(_ value: String) -> String {
        NexusDiagnosticsStore.hashID(value)
    }
}

// MARK: - Скрытый жест: три тапа по вкладке «Чаты»

/// Детектор тройного тапа в коротком окне. Один и тот же для iOS и Android;
/// первый/второй тап не меняют обычное поведение вкладки. После срабатывания
/// счётчик сбрасывается, поэтому четвёртый тап начинает новую серию.
struct NexusTripleTapDetector: Equatable {
    let window: TimeInterval
    private(set) var taps: [Date] = []

    init(window: TimeInterval = 1.2) {
        self.window = window
    }

    /// Регистрирует тап; `true` — это третий тап в окне (открыть диагностику).
    mutating func registerTap(at date: Date = Date()) -> Bool {
        taps = taps.filter { date.timeIntervalSince($0) <= window }
        taps.append(date)
        if taps.count >= 3 {
            taps.removeAll()
            return true
        }
        return false
    }

    mutating func reset() {
        taps.removeAll()
    }
}

// MARK: - SHA-256 (Foundation-only, без CryptoKit)

/// Маленькая SHA-256 для хеширования идентификаторов. Нужна потому, что
/// CryptoKit недоступен на Android/Skip, а общий журнал обязан работать
/// одинаково на обеих платформах.
private enum NexusDiagnosticSHA256 {
    private static let constants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]

    private static func rotateRight(_ value: UInt32, _ bits: UInt32) -> UInt32 {
        (value >> bits) | (value << (32 - bits))
    }

    static func digest(_ input: [UInt8]) -> [UInt8] {
        var state: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]
        var message = input
        let bitLength = UInt64(input.count) &* 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
        }
        var schedule = [UInt32](repeating: 0, count: 64)
        var chunk = 0
        while chunk < message.count {
            for index in 0..<16 {
                let base = chunk + index * 4
                schedule[index] = (UInt32(message[base]) << 24)
                    | (UInt32(message[base + 1]) << 16)
                    | (UInt32(message[base + 2]) << 8)
                    | UInt32(message[base + 3])
            }
            for index in 16..<64 {
                let x = schedule[index - 15]
                let y = schedule[index - 2]
                let s0 = rotateRight(x, 7) ^ rotateRight(x, 18) ^ (x >> 3)
                let s1 = rotateRight(y, 17) ^ rotateRight(y, 19) ^ (y >> 10)
                schedule[index] = schedule[index - 16] &+ s0 &+ schedule[index - 7] &+ s1
            }
            var a = state[0]
            var b = state[1]
            var c = state[2]
            var d = state[3]
            var e = state[4]
            var f = state[5]
            var g = state[6]
            var h = state[7]
            for index in 0..<64 {
                let s1 = rotateRight(e, 6) ^ rotateRight(e, 11) ^ rotateRight(e, 25)
                let choose = (e & f) ^ (~e & g)
                let temp1 = h &+ s1 &+ choose &+ constants[index] &+ schedule[index]
                let s0 = rotateRight(a, 2) ^ rotateRight(a, 13) ^ rotateRight(a, 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ majority
                h = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }
            state[0] = state[0] &+ a
            state[1] = state[1] &+ b
            state[2] = state[2] &+ c
            state[3] = state[3] &+ d
            state[4] = state[4] &+ e
            state[5] = state[5] &+ f
            state[6] = state[6] &+ g
            state[7] = state[7] &+ h
            chunk += 64
        }
        var output = [UInt8]()
        output.reserveCapacity(32)
        for word in state {
            output.append(UInt8((word >> 24) & 0xff))
            output.append(UInt8((word >> 16) & 0xff))
            output.append(UInt8((word >> 8) & 0xff))
            output.append(UInt8(word & 0xff))
        }
        return output
    }
}
