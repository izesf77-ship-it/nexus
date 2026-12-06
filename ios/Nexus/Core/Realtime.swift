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

@MainActor
final class RealtimeClient {
    private let api: APIClient
    private let session: URLSession

    private var runner: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var lastSeq: Int64
    private var stopped = true
    private var attempt = 0

    private var onEvent: ((RealtimeEvent) async -> Void)?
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

    func start(onEvent: @escaping (RealtimeEvent) async -> Void,
               onConnectionChange: @escaping (Bool) -> Void) {
        guard runner == nil else { return }
        self.onEvent = onEvent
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
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        onConnectionChange?(false)
    }

    private func run() async {
        while !stopped && !Task.isCancelled {
            do {
                try await connectAndPump()
            } catch {
                if stopped || Task.isCancelled { return }
                NexusLog.error("realtime: \(error.localizedDescription)")
            }
            onConnectionChange?(false)
            socket = nil
            guard !stopped else { return }

            attempt = min(attempt + 1, 5)
            let delay = min(pow(2.0, Double(attempt)), 30)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func connectAndPump() async throws {
        let ticket = try await api.wsTicket()
        guard let url = await api.webSocketURL(ticket: ticket, sinceSeq: lastSeq) else {
            throw URLError(.badURL)
        }
        let socket = session.webSocketTask(with: url)
        self.socket = socket
        socket.resume()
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
                // событие потерялось бы навсегда.
                await onEvent?(event)
                lastSeq = max(lastSeq, event.seq)
                try? await socket.send(.string("{\"type\":\"ack\",\"seq\":\(event.seq)}"))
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
}
