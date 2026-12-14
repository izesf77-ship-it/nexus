//
//  Realtime.swift
//  NEXUS
//
//  Транспорт событий: GET /v1/ws?ticket=…&since_seq=…
//
//  Access-токен в URL не передаётся — он попадает в логи прокси. Вместо него
//  клиент берёт одноразовый тикет (POST /v1/ws-ticket, TTL 60 c) и меняет его
//  на upgrade. Сервер отдаёт события в порядке seq и ждёт ACK; неподтверждённые
//  события остаются в outbox и приходят повторно после переподключения.
//

import Foundation
// On Linux and Android, URLSession lives in a separate module. Apple platforms
// do not have it, so the import is conditional rather than unconditional.
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct RealtimeFrame: Decodable {
    let type: String
    let event: RealtimeEvent?
    let seq: Int64?
    let headSeq: Int64?

    enum CodingKeys: String, CodingKey {
        case type, event, seq
        case headSeq = "head_seq"
    }
}

struct RealtimeEvent: Decodable {
    let seq: Int64
    let type: String
    let chatId: String?
    /// Совпадает по форме с APIMessage: сервер кладёт в outbox тот же объект.
    /// nil у служебных событий (chat.read, chat.delivered, message.deleted),
    /// у которых payload другой формы.
    let payload: APIMessage?
    /// Подтверждение прочтения или доставки.
    let receipt: RealtimeReceipt?
    let deleted: RealtimeDeleted?
    let reaction: RealtimeReaction?
    /// Эфемерные события шапки диалога: присутствие и «печатает…». Живут
    /// только в памяти сессии и никогда не пишутся в кэш сообщений.
    let presence: RealtimePresence?
    let typing: RealtimeTyping?
    /// Событие звонка (`call.invite`, `call.accept`, `call.reject`,
    /// `call.cancel`, `call.end`). Пейлоад — тот же APICall, что отдаёт REST,
    /// плюс actor_id. LiveKit-токена в нём нет: outbox долговечный, токен
    /// берут запросом `GET /v1/calls/{id}`.
    let call: APICall?

    enum CodingKeys: String, CodingKey {
        case seq, type, payload
        case chatId = "chat_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(Int64.self, forKey: .seq)
        type = try c.decode(String.self, forKey: .type)
        chatId = try c.decodeIfPresent(String.self, forKey: .chatId)
        payload = try? c.decodeIfPresent(APIMessage.self, forKey: .payload)
        receipt = try? c.decodeIfPresent(RealtimeReceipt.self, forKey: .payload)
        deleted = try? c.decodeIfPresent(RealtimeDeleted.self, forKey: .payload)
        reaction = try? c.decodeIfPresent(RealtimeReaction.self, forKey: .payload)
        presence = try? c.decodeIfPresent(RealtimePresence.self, forKey: .payload)
        typing = try? c.decodeIfPresent(RealtimeTyping.self, forKey: .payload)
        call = try? c.decodeIfPresent(APICall.self, forKey: .payload)
    }
}

struct RealtimeDeleted: Decodable {
    let chatId: String
    let messageId: String
    /// Отличает событие удаления от обычного сообщения: у APIMessage тоже
    /// есть chat_id и message_id, и без этого поля декодер принял бы каждое
    /// сообщение за удалённое.
    let deletedAt: String

    enum CodingKeys: String, CodingKey {
        case chatId = "chat_id"
        case messageId = "message_id"
        case deletedAt = "deleted_at"
    }
}

struct RealtimeReaction: Decodable {
    let chatId: String
    let messageId: String
    let userId: String
    let emoji: String
    let previous: String
    let action: String

    enum CodingKeys: String, CodingKey {
        case emoji, previous, action
        case chatId = "chat_id"
        case messageId = "message_id"
        case userId = "user_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chatId = try c.decode(String.self, forKey: .chatId)
        messageId = try c.decode(String.self, forKey: .messageId)
        userId = try c.decode(String.self, forKey: .userId)
        emoji = try c.decodeIfPresent(String.self, forKey: .emoji) ?? ""
        previous = try c.decodeIfPresent(String.self, forKey: .previous) ?? ""
        action = try c.decodeIfPresent(String.self, forKey: .action) ?? "set"
    }
}

struct RealtimeReceipt: Decodable {
    let chatId: String
    let userId: String
    let seq: Int64

    enum CodingKeys: String, CodingKey {
        case seq
        case chatId = "chat_id"
        case userId = "user_id"
    }
}

/// Присутствие человека из события WebSocket. Все поля, кроме автора,
/// необязательны намеренно: настройки приватности могут скрыть и статус, и
/// время визита. «Поле отсутствует» означает «неизвестно», а не «офлайн», и
/// клиент не должен дорисовывать ответ — «в сети» показывается только по
/// явному online/active от сервера.
struct RealtimePresence: Decodable {
    let userId: String
    let status: String?
    let lastSeenAt: String?
    let coarse: String?
    let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case status, coarse, state
        case userId = "user_id"
        case lastSeenAt = "last_seen_at"
        case lastSeenCoarse = "last_seen_coarse"
        case lastSeen = "last_seen"
        case expiresAt = "expires_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = try c.decode(String.self, forKey: .userId)
        // PROTOCOL.md называет поле `state`; текущий контракт — `status`.
        // Принимаем оба, чтобы не потерять событие из-за переименования.
        let rawStatus = try c.decodeIfPresent(String.self, forKey: .status)
        let rawState = try c.decodeIfPresent(String.self, forKey: .state)
        status = rawStatus ?? rawState
        let rawLastSeen = try c.decodeIfPresent(String.self, forKey: .lastSeenAt)
        let rawLastSeenLegacy = try c.decodeIfPresent(String.self, forKey: .lastSeen)
        lastSeenAt = rawLastSeen ?? rawLastSeenLegacy
        let rawCoarse = try c.decodeIfPresent(String.self, forKey: .lastSeenCoarse)
        let rawCoarseAlias = try c.decodeIfPresent(String.self, forKey: .coarse)
        coarse = rawCoarse ?? rawCoarseAlias
        expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
    }
}

/// «Печатает…» или «записывает голосовое…». Событие эфемерное: сервер его не
/// сохраняет, поэтому клиент обязан сам погасить индикатор по expires_at.
/// `action` по умолчанию «typing»: если сервер не прислал вид действия, это
/// обычный набор текста, а не выдуманная запись голосового.
struct RealtimeTyping: Decodable {
    let userId: String
    let chatId: String?
    let action: String
    let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case action, kind
        case userId = "user_id"
        case chatId = "chat_id"
        case expiresAt = "expires_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = try c.decode(String.self, forKey: .userId)
        chatId = try c.decodeIfPresent(String.self, forKey: .chatId)
        let rawAction = try c.decodeIfPresent(String.self, forKey: .action)
        let rawKind = try c.decodeIfPresent(String.self, forKey: .kind)
        action = rawAction ?? rawKind ?? "typing"
        expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
    }

    var isVoiceAction: Bool {
        switch action.lowercased() {
        case "voice", "voice_note", "recording_voice", "recording", "record_voice":
            return true
        default:
            return false
        }
    }
}

/// Кадр эфемерного сокета присутствия `/v1/ws/presence`. Это отдельный от
/// последовательного outbox-потока канал: у presence/typing нет seq, они не
/// сохраняются на сервере и не подтверждаются. Поля необязательны, потому что
/// кадры разного типа (ready / presence / typing / presence_pong / error).
struct PresenceFrame: Decodable, Sendable {
    let type: String
    let userId: String?
    let chatId: String?
    /// «online» или «offline» — только у кадра presence.
    let status: String?
    /// «text», «voice», «photo» или «none» — только у кадра typing.
    /// «none» означает явную остановку: пузырь нужно убрать сразу, не
    /// дожидаясь expires_at.
    let kind: String?
    /// «start» или «stop» — действие кадра typing. Необязательно: старый
    /// сервер его не присылал, и тогда решение принимается по kind.
    let action: String?
    let lastSeenAt: String?
    /// Огрублённое время визита: recently / today / week / long_ago.
    let lastSeenCoarse: String?
    let expiresAt: String?
    let heartbeatSeconds: Int?

    enum CodingKeys: String, CodingKey {
        case type, status, kind, action
        case userId = "user_id"
        case chatId = "chat_id"
        case lastSeenAt = "last_seen_at"
        case lastSeenCoarse = "last_seen_coarse"
        case expiresAt = "expires_at"
        case heartbeatSeconds = "heartbeat_seconds"
    }

    /// Явная остановка индикатора: либо новый kind "none", либо action "stop".
    var isTypingStop: Bool {
        (kind ?? "").lowercased() == "none" || (action ?? "").lowercased() == "stop"
    }
}

// MARK: - Контракт применения события

/// Результат применения события приложением.
///
/// ACK и сдвиг `lastSeq` допустимы только для `.applied` и `.drop`.
/// `.retry` — временная ошибка (например, MLS-сообщение не открылось из-за
/// пропущенного commit'а): подтверждённое, но не применённое событие потерялось
/// бы навсегда, поэтому RealtimeClient сначала пробует восстановление через
/// REST/историю и не подтверждает событие.
enum RealtimeApplyResult: Sendable, Equatable {
    /// Событие применено к состоянию (сообщение показано/сохранено).
    case applied
    /// Временная ошибка: применить сейчас нельзя, но событие не должно
    /// потеряться. Не ACK-им; восстановление + повтор, затем переподключение.
    case retry
    /// Событие намеренно не применяется (не относится к этой сессии/чату,
    /// устарело). Подтверждаем, чтобы не блокировать поток.
    case drop
}

/// Политика подтверждений realtime-потока.
///
/// Отделена от сокета, чтобы правила «не ACK-ить неприменённое»,
/// идемпотентность дубликатов и ограниченность повторов проверялись тестами
/// без сети.
struct RealtimeAckTracker {
    enum FailureDecision: Equatable {
        /// Ещё есть попытки: восстановление и повторное применение без ACK.
        case retryAfterRecovery
        /// Лимит исчерпан: восстановление, затем ACK. Event не должен вечно
        /// держать outbox: его данные всё равно доступны через REST/историю.
        case dropAfterRecovery
    }

    let maxAttempts: Int
    private(set) var attempts: [Int64: Int] = [:]

    init(maxAttempts: Int = 4) {
        self.maxAttempts = max(1, maxAttempts)
    }

    /// Событие с `seq <= lastAcknowledged` уже применено и подтверждено
    /// (например, ACK потерялся, а сервер повторил событие). Повторно его
    /// применять нельзя: MLS-ключи одноразовые, а действия — не идемпотентны.
    func isDuplicate(seq: Int64, lastAcknowledged: Int64) -> Bool {
        seq <= lastAcknowledged
    }

    /// Считает неудачную попытку применения. `seq` — ключ счётчика: после
    /// переподключения сервер пришлёт то же событие, и лимит продолжит
    /// действовать, а не начнётся заново.
    mutating func registerFailure(seq: Int64) -> FailureDecision {
        let count = (attempts[seq] ?? 0) + 1
        attempts[seq] = min(count, maxAttempts)
        pruneAttemptsIfNeeded()
        return count < maxAttempts ? .retryAfterRecovery : .dropAfterRecovery
    }

    mutating func registerSuccess(seq: Int64) {
        attempts.removeValue(forKey: seq)
        pruneAttemptsIfNeeded()
    }

    /// Сколько неудачных попыток уже было у события (для диагностики).
    func attemptCount(_ seq: Int64) -> Int { attempts[seq] ?? 0 }

    /// Счётчики старых seq не нужны: поток монотонный. Держим словарь
    /// маленьким, чтобы долгая сессия не копила мусор. Ограничение действует
    /// и на серию неудач без единого успеха.
    private mutating func pruneAttemptsIfNeeded() {
        if attempts.count > 64 {
            attempts = Dictionary(uniqueKeysWithValues:
                attempts.keys.sorted().suffix(32).map { ($0, attempts[$0]!) })
        }
    }
}

@MainActor
final class RealtimeClient {
    private let api: APIClient
    private let session: URLSession

    private var runner: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var lastSeq: Int64
    private var stopped = true
    private var attempt = 0
    private var ackTracker = RealtimeAckTracker()

    private var applyHandler: ((RealtimeEvent) async -> RealtimeApplyResult)?
    private var recoveryHandler: ((RealtimeEvent) async -> Bool)?
    private var onConnectionChange: ((Bool) -> Void)?

    init(api: APIClient, sinceSeq: Int64 = 0) {
        self.api = api
        self.lastSeq = sinceSeq
        let cfg = URLSessionConfiguration.default
        // Read-only in swift-corelibs-foundation (Linux, Android). The socket
        // reconnects on its own there, so the flag is not needed.
        #if !canImport(FoundationNetworking)
        cfg.waitsForConnectivity = true
        #endif
        self.session = URLSession(configuration: cfg)
    }

    var isConnected: Bool { socket != nil }

    /// Совместимый вход: приложение не сообщает о результате применения, и
    /// событие подтверждается сразу. Этот путь сохранён для старого кода; новые
    /// вызовы обязаны использовать `start(apply:recover:onConnectionChange:)`,
    /// иначе сообщение, которое не удалось применить, будет подтверждено и
    /// потеряно.
    func start(onEvent: @escaping (RealtimeEvent) async -> Void,
               onConnectionChange: @escaping (Bool) -> Void) {
        start(apply: { event in
            await onEvent(event)
            return .applied
        }, recover: nil, onConnectionChange: onConnectionChange)
    }

    /// Основной вход: приложение возвращает, применено ли событие.
    ///
    /// `recover` вызывается перед повтором/ACK и должен восстановить состояние
    /// из REST/истории (например, догрузить пропущенный MLS commit). Возврат
    /// `false` означает, что восстановить сейчас не удалось — клиент не
    /// подтверждает событие и переподключается, чтобы сервер прислал его снова.
    func start(apply: @escaping (RealtimeEvent) async -> RealtimeApplyResult,
               recover: ((RealtimeEvent) async -> Bool)? = nil,
               onConnectionChange: @escaping (Bool) -> Void) {
        guard runner == nil else { return }
        self.applyHandler = apply
        self.recoveryHandler = recover
        self.ackTracker = RealtimeAckTracker()
        self.onConnectionChange = onConnectionChange
        stopped = false
        runner = Task { [weak self] in
            guard let self else { return }
            await self.run()
        }
    }

    func stop() {
        let wasRunning = !stopped || socket != nil
        stopped = true
        runner?.cancel()
        runner = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        if wasRunning {
            NexusDiagnostics.record(.wsDisconnected, result: "stopped",
                                    fields: [.reason: "client_stopped",
                                             .wsState: "disconnected"])
        }
        onConnectionChange?(false)
    }

    private func run() async {
        while !stopped && !Task.isCancelled {
            do {
                try await connectAndPump()
            } catch {
                if stopped || Task.isCancelled { return }
                NexusLog.error("realtime: \(error.localizedDescription)")
                NexusDiagnostics.record(.wsDisconnected, result: "error",
                                        fields: [.reason: "connection_lost",
                                                 .errorClass: "ws_error",
                                                 .wsState: "disconnected"])
            }
            onConnectionChange?(false)
            socket = nil
            guard !stopped else { return }

            attempt = min(attempt + 1, 5)
            let delay = min(pow(2.0, Double(attempt)), 30)
            NexusDiagnostics.record(.wsReconnectScheduled, fields: [
                .attempt: String(attempt),
                .durationMS: String(Int(delay * 1000)),
                .wsState: "connecting",
            ])
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func connectAndPump() async throws {
        NexusDiagnostics.record(.wsConnecting, fields: [.attempt: String(attempt),
                                                        .wsState: "connecting"])
        let ticket: String
        do {
            ticket = try await api.wsTicket()
        } catch {
            NexusDiagnostics.error(.wsTicketFailed, result: "failed", fields: [
                .attempt: String(attempt),
                .errorClass: "ticket_failed",
            ])
            throw error
        }
        guard let url = await api.webSocketURL(ticket: ticket, sinceSeq: lastSeq) else {
            NexusDiagnostics.error(.wsTicketFailed, result: "failed", fields: [
                .attempt: String(attempt),
                .errorClass: "bad_url",
            ])
            throw URLError(.badURL)
        }
        let socket = session.webSocketTask(with: url)
        self.socket = socket
        socket.resume()
        NexusDiagnostics.record(.wsConnected, fields: [
            .attempt: String(attempt),
            .wsState: "connected",
        ])
        onConnectionChange?(true)
        attempt = 0

        while !stopped {
            let message = try await socket.receive()
            guard case .string(let text) = message,
                  let data = text.data(using: .utf8),
                  let frame = try? JSONDecoder().decode(RealtimeFrame.self, from: data)
            else { continue }

            switch frame.type {
            case "event":
                guard let event = frame.event else { continue }
                // Обрабатываем до ACK: подтверждённое, но не применённое
                // событие потерялось бы навсегда. Если применить не удалось и
                // восстановление не помогло — переподключаемся без ACK, чтобы
                // сервер выдал событие повторно с прежнего since_seq.
                if await applyEvent(event, socket: socket) == .reconnectWithoutAck {
                    socket.cancel(with: .goingAway, reason: nil)
                    return
                }
            case "ready":
                // Backlog уже пришёл до этого кадра; lastSeq двигают события,
                // а не заголовок, иначе ACK ушёл бы за неприменённое событие.
                break
            default:
                break
            }
        }
        socket.cancel(with: .normalClosure, reason: nil)
    }

    private enum EventOutcome {
        case continueStream
        case reconnectWithoutAck
    }

    private func applyEvent(_ event: RealtimeEvent,
                            socket: URLSessionWebSocketTask) async -> EventOutcome {
        // Уже применённое и подтверждённое событие (потерянный ACK, реплей
        // outbox): повторно не применяем, только подтверждаем ещё раз.
        if ackTracker.isDuplicate(seq: event.seq, lastAcknowledged: lastSeq) {
            NexusDiagnostics.record(.wsEventDuplicate, fields: [
                .eventSeq: String(event.seq),
                .kind: event.type,
                .transport: "ws",
            ])
            await sendAck(seq: event.seq, socket: socket)
            return .continueStream
        }
        guard let applyHandler else { return .continueStream }

        while !stopped, !Task.isCancelled {
            let result = await applyHandler(event)
            switch result {
            case .applied:
                ackTracker.registerSuccess(seq: event.seq)
                lastSeq = max(lastSeq, event.seq)
                await sendAck(seq: event.seq, socket: socket)
                return .continueStream
            case .drop:
                // Событие осознанно не для этой сессии/чата. ACK обязателен,
                // иначе outbox будет вечно возвращать один и тот же кадр.
                ackTracker.registerSuccess(seq: event.seq)
                lastSeq = max(lastSeq, event.seq)
                NexusLog.error("realtime: event \(event.seq) (\(event.type)) dropped as not applicable")
                NexusDiagnostics.record(.wsEventDropped, result: "dropped", fields: [
                    .eventSeq: String(event.seq),
                    .kind: event.type,
                    .transport: "ws",
                    .reason: "not_applicable",
                ])
                await sendAck(seq: event.seq, socket: socket)
                return .continueStream
            case .retry:
                let decision = ackTracker.registerFailure(seq: event.seq)
                NexusDiagnostics.record(.wsEventRetry, result: "retry", fields: [
                    .eventSeq: String(event.seq),
                    .kind: event.type,
                    .transport: "ws",
                    .attempt: String(ackTracker.attemptCount(event.seq)),
                ])
                // Восстановление — до ACK: временная ошибка (MLS не открыл
                // сообщение) чаще всего лечится догрузкой истории/перечитыванием
                // звонка, после чего событие применяется повторно.
                let recovered: Bool
                if let recoveryHandler {
                    recovered = await recoveryHandler(event)
                } else {
                    recovered = false
                }
                switch decision {
                case .retryAfterRecovery:
                    NexusLog.error("realtime: event \(event.seq) (\(event.type)) not applied; recovery=\(recovered); no ack")
                    if recovered {
                        // Состояние восстановлено — повторяем применение того
                        // же события, не переподключаясь и не ACK-ая.
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        continue
                    }
                    // Восстановления нет: не подтверждаем. Переподключение с
                    // прежним lastSeq заставит сервер прислать событие снова.
                    return .reconnectWithoutAck
                case .dropAfterRecovery:
                    // Лимит повторов: не держим поток вечно на одном яде.
                    // Восстановление уже вызвано; подтверждаем, чтобы
                    // последующие события дошли, а данные остаются в истории.
                    NexusLog.error("realtime: event \(event.seq) (\(event.type)) dropped after \(ackTracker.maxAttempts) attempts; recovery=\(recovered); acked")
                    NexusDiagnostics.record(.wsEventDropped,
                                            result: "dropped_after_retries",
                                            fields: [
                                                .eventSeq: String(event.seq),
                                                .kind: event.type,
                                                .transport: "ws",
                                                .attempt: String(ackTracker.attemptCount(event.seq)),
                                                .reason: "retry_budget_exhausted",
                                            ])
                    ackTracker.registerSuccess(seq: event.seq)
                    lastSeq = max(lastSeq, event.seq)
                    await sendAck(seq: event.seq, socket: socket)
                    return .continueStream
                }
            }
        }
        return .reconnectWithoutAck
    }

    private func sendAck(seq: Int64, socket: URLSessionWebSocketTask) async {
        try? await socket.send(.string("{\"type\":\"ack\",\"seq\":\(seq)}"))
    }
}

/// Клиент эфемерного сокета присутствия (`/v1/ws/presence`). Отдельный от
/// RealtimeClient: тот ведёт последовательный поток с подтверждениями, а
/// presence/typing живут секунды и не должны попадать в seq-поток. Клиент сам
/// шлёт presence_ping (иначе сервер закроет сокет по таймауту) и сам
/// переподключается с тем же backoff, что и основной транспорт.
@MainActor
final class PresenceClient {
    private let api: APIClient
    private let session: URLSession

    private var runner: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var stopped = true
    private var attempt = 0
    /// Лимит тишины, который объявил сервер в кадре ready. Пингуем вчетверо чаще.
    private var heartbeat: TimeInterval = 90

    private var onPresence: ((PresenceFrame) async -> Void)?
    private var onTyping: ((PresenceFrame) async -> Void)?
    private var onConnectionChange: ((Bool) -> Void)?

    /// Последнее исходящее намерение «печатает…», которое ещё не ушло в
    /// сокет. Хранится не очередь, а именно намерение: повторять устаревшие
    /// кадры бессмысленно, а после переподключения важно восстановить
    /// текущее состояние.
    private var pendingTyping: (chatID: String, kind: String, at: Date)?
    /// Сколько живёт неотправленное намерение. Дольше — собеседник всё равно
    /// не должен видеть индикатор, и врать ему не нужно.
    private let typingIntentTTL: TimeInterval = 8

    init(api: APIClient) {
        self.api = api
        let cfg = URLSessionConfiguration.default
        // Read-only in swift-corelibs-foundation (Linux, Android). The socket
        // reconnects on its own there, so the flag is not needed.
        #if !canImport(FoundationNetworking)
        cfg.waitsForConnectivity = true
        #endif
        self.session = URLSession(configuration: cfg)
    }

    var isConnected: Bool { socket != nil }

    func start(onPresence: @escaping (PresenceFrame) async -> Void,
               onTyping: @escaping (PresenceFrame) async -> Void,
               onConnectionChange: @escaping (Bool) -> Void) {
        guard runner == nil else { return }
        self.onPresence = onPresence
        self.onTyping = onTyping
        self.onConnectionChange = onConnectionChange
        stopped = false
        runner = Task { [weak self] in
            guard let self else { return }
            await self.run()
        }
    }

    func stop() {
        stopped = true
        runner?.cancel()
        runner = nil
        pingTask?.cancel()
        pingTask = nil
        pendingTyping = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        onConnectionChange?(false)
    }

    /// Отправляет эфемерный кадр «печатает текст / записывает голосовое /
    /// отправляет фото» или явную остановку (`kind: "none"`). Это исходящие
    /// кадры `/v1/ws/presence`; остановка нужна, чтобы пузырь у собеседника
    /// исчез сразу, а не по `expires_at`.
    ///
    /// Если сокет сейчас не подключён, намерение запоминается: после
    /// переподключения (`ready`) оно отправится, а не потеряется молча.
    func sendTyping(chatID: String, kind: String) {
        guard !chatID.isEmpty else { return }
        pendingTyping = (chatID: chatID,
                         kind: Self.normalizedTypingKind(kind),
                         at: Date())
        guard socket != nil else { return }
        Task { await self.flushTyping() }
    }

    /// Погасить любое исходящее состояние в чате. Отдельный кадр, потому что
    /// сервер только по нему убирает индикатор у собеседника немедленно.
    func stopTyping(chatID: String) {
        sendTyping(chatID: chatID, kind: "none")
    }

    /// Приводит вид к значениям, которые принимает сервер. Незнакомое
    /// действие считаем набором текста: выдумывать запись голосового нельзя.
    private static func normalizedTypingKind(_ kind: String) -> String {
        switch kind.lowercased() {
        case "none", "stop", "stopped", "cancel":
            return "none"
        case "voice", "voice_note", "recording", "record", "record_voice":
            return "voice"
        case "photo", "image", "upload", "photo_upload":
            return "photo"
        default:
            return "text"
        }
    }

    /// Отдаёт ожидающее намерение, если сокет жив и намерение ещё осмысленно.
    /// Ошибка отправки оставляет его в очереди: receive() рано или поздно
    /// упадёт, run() переподключится и вызовет flushTyping снова.
    private func flushTyping() async {
        guard let socket, let intent = pendingTyping else { return }
        guard Date().timeIntervalSince(intent.at) <= typingIntentTTL else {
            pendingTyping = nil
            return
        }
        let text = "{\"type\":\"typing\",\"chat_id\":\"\(intent.chatID)\",\"kind\":\"\(intent.kind)\"}"
        do {
            try await socket.send(.string(text))
            // Не затираем более новое намерение, пришедшее во время send.
            if pendingTyping?.at == intent.at {
                pendingTyping = nil
            }
        } catch {
            NexusLog.error("presence typing send: \(error.localizedDescription)")
        }
    }

    /// Форсирует переподключение после возврата из фона: пока приложение
    /// спало, сокет мог умереть незаметно, а receive() не узнает об этом до
    /// ошибки сети. Переподключение заодно перечитывает присутствие через
    /// onConnectionChange(true) в AppSession.
    func reconnectNow() {
        guard !stopped else { return }
        socket?.cancel(with: .goingAway, reason: nil)
    }

    private func run() async {
        while !stopped && !Task.isCancelled {
            do {
                try await connectAndPump()
            } catch {
                if stopped || Task.isCancelled { return }
                NexusLog.error("presence: \(error.localizedDescription)")
            }
            // Связь с сервером потеряна: статусы собеседников больше не
            // подтверждаются, и показывать «в сети» по старым данным нельзя.
            onConnectionChange?(false)
            pingTask?.cancel()
            pingTask = nil
            socket = nil
            guard !stopped else { return }

            attempt = min(attempt + 1, 5)
            let delay = min(pow(2.0, Double(attempt)), 30)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if stopped { return }
        }
    }

    private func connectAndPump() async throws {
        let ticket = try await api.wsTicket()
        guard let url = await api.presenceWebSocketURL(ticket: ticket) else {
            throw URLError(.badURL)
        }
        let socket = session.webSocketTask(with: url)
        self.socket = socket
        socket.resume()
        onConnectionChange?(true)
        attempt = 0
        await sendPing()
        startPing()

        while !stopped {
            let message = try await socket.receive()
            guard case .string(let text) = message,
                  let data = text.data(using: .utf8),
                  let frame = try? JSONDecoder().decode(PresenceFrame.self, from: data)
            else { continue }

            switch frame.type {
            case "ready":
                // Сервер сообщает свой таймаут тишины; пингуем вчетверо
                // чаще, чтобы один пропуск не выглядел мёртвым соединением.
                if let seconds = frame.heartbeatSeconds, seconds > 0 {
                    heartbeat = TimeInterval(seconds)
                    startPing()
                }
                // Сокет поднялся: восстанавливаем «печатает…», которое не
                // ушло из-за разрыва. Без этого индикатор пропадал бы до
                // следующего нажатия клавиши.
                await flushTyping()
            case "presence":
                await onPresence?(frame)
            case "typing":
                await onTyping?(frame)
            default:
                // presence_pong, error и незнакомые кадры ничего не меняют:
                // эфемерный канал не требует подтверждений.
                break
            }
        }
        socket.cancel(with: .normalClosure, reason: nil)
    }

    private func startPing() {
        pingTask?.cancel()
        // Сервер закрывает сокет после heartbeat_seconds тишины; пингуем
        // вчетверо чаще (~22 с при штатных 90 с), как и советует протокол.
        let interval = max(10, heartbeat / 4)
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await self.sendPing()
            }
        }
    }

    private func sendPing() async {
        guard let socket else { return }
        try? await socket.send(.string("{\"type\":\"presence_ping\"}"))
    }
}
