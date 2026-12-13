//
//  CallsClient.swift
//  NEXUS
//
//  REST-часть звонков. Контракт зафиксирован вместе с internal/mvp/calls.go:
//
//  POST /v1/chats/{chat_id}/calls          {"kind":"audio"|"video","client_call_id":…}
//  POST /v1/calls/{id}/accept              {}
//  POST /v1/calls/{id}/reject              {} | {"reason":"declined"}
//  POST /v1/calls/{id}/cancel              {}
//  POST /v1/calls/{id}/end                 {}
//  GET  /v1/calls/{id}                     APICall (+ свежий livekit, пока жив)
//  GET  /v1/calls/history?before=&limit=   {"calls":[…],"has_more":bool}
//
//  Все ответы — APICall. `livekit` приходит на create (звонящему), accept
//  (принявшему) и на GET, пока звонок жив; в WS-событиях токена нет.
//
//  Файл входит в общий таргет NexusCore (Package.swift): это расширение
//  APIClient и оно пользуется его внутренним request(), поэтому Android/Skip
//  собирает его вместе с остальным сетевым слоем, а не дублирует REST-клиент.
//  Общий слой звонка (NexusCallCore) обращается к этим методам через
//  NXCallTransport; сам APIClient здесь не меняется.
//

import Foundation
// On Linux and Android URLSession lives in a separate module. This file is
// iOS-only today, but the import stays conditional so it can be moved into the
// shared Skip target without an #if-editing pass.
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Пустое тело `{}`: сервер разбирает JSON строго и пустой поток превращает в
/// 400 на эндпоинтах, которые ждут хотя бы объект.
private struct NXCallEmpty: Codable {}

extension APIClient {
    /// Создаёт звонок в личном чате. `clientCallId` — идемпотентный ключ:
    /// повтор запроса с тем же значением не создаёт второй звонок (сервер
    /// отвечает 200 и `duplicate: true`), поэтому клиент может смело
    /// повторять запрос после обрыва сети.
    func createCall(chatId: String,
                    kind: APICallKind,
                    clientCallId: String) async throws -> APICall {
        struct Body: Encodable {
            let kind: String
            let clientCallId: String
            enum CodingKeys: String, CodingKey {
                case kind
                case clientCallId = "client_call_id"
            }
        }
        return try await request("POST", "/v1/chats/\(chatId)/calls",
                                 body: Body(kind: kind.rawValue,
                                            clientCallId: clientCallId))
    }

    func call(id: String) async throws -> APICall {
        try await request("GET", "/v1/calls/\(id)", body: Optional<NXCallEmpty>.none)
    }

    /// Принять входящий. Ответ содержит персональный LiveKit-токен этого
    /// устройства — без него медиа не поднять.
    func acceptCall(id: String) async throws -> APICall {
        try await request("POST", "/v1/calls/\(id)/accept", body: NXCallEmpty())
    }

    func rejectCall(id: String, reason: String? = nil) async throws -> APICall {
        struct Body: Encodable {
            let reason: String?
        }
        return try await request("POST", "/v1/calls/\(id)/reject",
                                 body: Body(reason: reason))
    }

    /// Отменить исходящий звонок, который ещё не приняли.
    func cancelCall(id: String) async throws -> APICall {
        try await request("POST", "/v1/calls/\(id)/cancel", body: NXCallEmpty())
    }

    /// Завершить активный звонок.
    func endCall(id: String) async throws -> APICall {
        try await request("POST", "/v1/calls/\(id)/end", body: NXCallEmpty())
    }

    /// История звонков, новые первыми. `before` — эксклюзивный курсор:
    /// call_id или RFC 3339 (сервер понимает оба). Timestamp содержит `:`,
    /// поэтому значение кодируется как query-компонент, а не вставляется
    /// в путь сырым.
    func callHistory(before: String? = nil, limit: Int = 50) async throws -> APICallHistoryPage {
        var path = "/v1/calls/history?limit=\(max(1, min(limit, 100)))"
        if let before, !before.isEmpty,
           let encoded = before.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&before=\(encoded)"
        }
        return try await request("GET", path, body: Optional<NXCallEmpty>.none)
    }
}

// MARK: - Кто на другом конце (viewer-relative)

/// Причина, по которой серверный `peer` нельзя показывать человеку. Коды
/// безопасны для лога: ни имён, ни username, ни аватаров.
enum NXCallPeerIssue: String, Equatable {
    /// Зритель ещё неизвестен (холодный старт или VoIP-push до входа):
    /// доказать, что peer — не сам зритель, нельзя, поэтому подпись
    /// остаётся нейтральной.
    case noViewer
    /// Сервер не прислал профиль собеседника.
    case missingPeer
    /// `peer.id == me.id`: это баг, при котором принимающий видел себя
    /// звонящим. Такое имя нельзя ни показывать, ни отчитывать в CallKit.
    case peerIsViewer
    /// Входящий: `peer.id` не совпал с `initiator_id`. Значит, это не тот
    /// человек, который звонит, и подставлять его имя нельзя.
    case peerNotInitiator
    /// Профиль без идентификатора: сверить его с initiator_id невозможно.
    case emptyPeerID
}

/// Результат проверки `APICall.peer` относительно текущего зрителя.
struct NXCallViewerPeer: Equatable {
    let peer: APIUser?
    let issue: NXCallPeerIssue?

    var isResolved: Bool { peer != nil }
}

extension APICall {
    /// Профиль другого участника звонка с точки зрения `viewerID`.
    ///
    /// Контракт сервера (`internal/mvp/calls.go`, `callPeer`): `peer` уже
    /// относительно смотрящего — принимающий видит инициатора, инициатор
    /// видит вызываемого. Клиент обязан это проверять, а не доверять слепо:
    /// ошибка «B получил в peer самого себя» показывала человеку его
    /// собственный профиль как звонящего.
    ///
    /// Правила:
    ///   * неизвестный viewer — нейтрально (доказать безопасность нельзя);
    ///   * без peer — нейтрально;
    ///   * peer == viewer — отвергнуть (self-reference);
    ///   * входящий (initiator ≠ viewer): peer обязан быть initiator;
    ///   * исходящий (initiator == viewer): peer — вызываемый, не viewer.
    func viewerRelativePeer(viewerID: String?) -> NXCallViewerPeer {
        guard let viewerID, !viewerID.isEmpty else {
            return NXCallViewerPeer(peer: nil, issue: .noViewer)
        }
        guard let peer else {
            return NXCallViewerPeer(peer: nil, issue: .missingPeer)
        }
        guard !peer.id.isEmpty else {
            return NXCallViewerPeer(peer: nil, issue: .emptyPeerID)
        }
        guard peer.id != viewerID else {
            return NXCallViewerPeer(peer: nil, issue: .peerIsViewer)
        }
        if !initiatorId.isEmpty, initiatorId != viewerID, peer.id != initiatorId {
            return NXCallViewerPeer(peer: nil, issue: .peerNotInitiator)
        }
        return NXCallViewerPeer(peer: peer, issue: nil)
    }

    /// Входящий ли звонок для указанного зрителя. Пустой `initiator_id`
    /// (старый сервер) не даёт доказательства, поэтому входящим он считается
    /// только когда инициатор известен и это не сам зритель.
    func isIncomingCall(for viewerID: String?) -> Bool {
        guard let viewerID, !viewerID.isEmpty, !initiatorId.isEmpty else { return false }
        return initiatorId != viewerID
    }
}

// MARK: - Прочитанность (авторитетный серверный маркер)

/// Правила прочитанности без сети и UserDefaults: так поведение «локальный
/// маркер не блокирует синхронизацию» проверяется юнит-тестами.
enum NXReadReceiptPolicy {
    /// Какой seq можно честно отправить как прочитанный.
    ///
    /// `processedMaxSeq` — максимум по сообщениям, которые клиент уже
    /// расшифровал и показал. `chatLastSeq` — серверные метаданные чата: они
    /// допустимы только когда истории на устройстве ещё нет (явное действие
    /// «отметить прочитанным» в списке чатов).
    ///
    /// `unresolvedMinSeq` — самый старый MLS-application, который не открылся.
    /// Через него шагать нельзя: сервер считает unread по
    /// `chat_seq > last_read_seq`, поэтому нерасшифрованное сообщение стало бы
    /// «прочитанным» навсегда. Барьер общий с Android — `MLSChat.readThroughSeq`.
    ///
    /// `serverConfirmed` — `last_read_seq`, уже подтверждённый сервером в этой
    /// сессии. Барьер, который сервер уже перешагнул раньше (например, маркер
    /// стоял выше, пока сообщение ещё открывалось), не имеет права «откатить»
    /// отправку: мы не двигаем маркер назад, но и не блокируем им новые
    /// прочитанные сообщения.
    static func target(processedMaxSeq: Int64,
                       chatLastSeq: Int64,
                       unresolvedMinSeq: Int64?,
                       serverConfirmed: Int64 = 0) -> Int64? {
        let displayed = processedMaxSeq > 0 ? processedMaxSeq : chatLastSeq
        guard displayed > 0 else { return nil }
        let effectiveBarrier = (unresolvedMinSeq ?? 0) > serverConfirmed
            ? unresolvedMinSeq
            : nil
        return MLSChat.readThroughSeq(displayedMaxSeq: displayed,
                                      unresolvedMinSeq: effectiveBarrier)
    }

    /// Единственное, что может отменить запрос, — `last_read_seq`,
    /// подтверждённый сервером в текущей сессии. Персистентный локальный
    /// маркер сюда не входит: если он окажется впереди сервера, он навсегда
    /// заблокировал бы синхронизацию прочитанности.
    static func shouldSend(target: Int64, serverConfirmed: Int64) -> Bool {
        target > serverConfirmed
    }

    /// Гасить счётчик непрочитанных можно только когда сервер подтвердил
    /// весь диапазон. Меньший `last_read_seq` (сервер хранит GREATEST, так
    /// быть не должно) — не повод рисовать «прочитано всё».
    static func clearsUnread(serverLastRead: Int64, target: Int64) -> Bool {
        serverLastRead >= target
    }

    /// Можно ли гасить локальный счётчик непрочитанных после ответа сервера.
    /// Одного `clearsUnread` мало: если read receipt упёрся в барьер
    /// неразобранного MLS, сервер подтвердил только часть показанного, и
    /// «ноль непрочитанных» скрыл бы сообщение, которого человек не видел.
    /// `processedMaxSeq == 0` — явное действие без загруженной истории, там
    /// серверный маркер и есть вся правда.
    static func unreadCanClear(serverLastRead: Int64,
                               target: Int64,
                               processedMaxSeq: Int64) -> Bool {
        guard clearsUnread(serverLastRead: serverLastRead, target: target) else { return false }
        return serverLastRead >= processedMaxSeq
    }
}

extension APIClient {
    /// `POST /v1/chats/{id}/read` с авторитетным ответом `last_read_seq`.
    ///
    /// Сервер двигает маркер через GREATEST, поэтому его ответ — истина даже
    /// если другое устройство прочитало дальше. Возвращаем именно серверное
    /// значение, а не отправленный seq: клиент не имеет права хранить
    /// собственный счётчик впереди сервера.
    @discardableResult
    func sendReadReceipt(chatId: String, seq: Int64) async throws -> Int64 {
        struct Body: Encodable { let seq: Int64 }
        struct Response: Decodable {
            let lastReadSeq: Int64

            enum CodingKeys: String, CodingKey {
                case lastReadSeq = "last_read_seq"
            }
        }
        let response: Response = try await request("POST",
                                                   "/v1/chats/\(chatId)/read",
                                                   body: Body(seq: seq))
        return response.lastReadSeq
    }
}
