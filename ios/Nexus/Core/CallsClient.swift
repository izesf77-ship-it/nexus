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
