//
//  NXCallTransport.swift
//  NEXUS / NexusCallCore
//
//  Сетевые операции звонка. Контракт зафиксирован вместе с internal/mvp/calls.go:
//
//  POST /v1/chats/{chat_id}/calls          {"kind":"audio"|"video","client_call_id":…}
//  POST /v1/calls/{id}/accept              {}
//  POST /v1/calls/{id}/reject              {} | {"reason":"declined"}
//  POST /v1/calls/{id}/cancel              {}
//  POST /v1/calls/{id}/end                 {}
//  GET  /v1/calls/{id}                     APICall (+ свежий livekit, пока жив)
//  GET  /v1/calls/history?before=&limit=   {"calls":[…],"has_more":bool}
//
//  Сам REST-клиент — методы APIClient в ios/Nexus/Core/CallsClient.swift: они
//  лежат в NexusCore, потому что это расширение APIClient и оно пользуется его
//  внутренним request(). Общий слой звонка зависит только от протокола
//  NXCallTransport, поэтому состояние звонка остаётся проверяемым подменой
//  транспорта (юнит-тесты) и не знает, как устроен URLSession.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(NexusCore)
import NexusCore
#endif

/// Все сетевые операции звонка. Протокол существует ради проверяемости:
/// состояние машины звонка можно прогнать юнит-тестами с транспортом-заглушкой,
/// а не изображать звонки на живом сервере.
protocol NXCallTransport {
    func createCall(chatId: String, kind: APICallKind, clientCallId: String) async throws -> APICall
    func fetchCall(id: String) async throws -> APICall
    func acceptCall(id: String) async throws -> APICall
    func rejectCall(id: String, reason: String?) async throws -> APICall
    func cancelCall(id: String) async throws -> APICall
    func endCall(id: String) async throws -> APICall
    /// `GET /v1/calls/history`. `before` — cursor: call_id или RFC 3339.
    func callHistory(before: String?, limit: Int) async throws -> APICallHistoryPage
    /// Звонок из профиля: сервер создаёт (или находит) личный чат по peer id.
    func createDirectChat(peerId: String) async throws -> APIChat
}

/// Настоящий транспорт поверх APIClient. Ничего не решает: только вызывает
/// методы CallsClient.swift и возвращает серверные ответы как есть.
final class NXCallAPITransport: NXCallTransport {
    private let api: APIClient

    init(api: APIClient) {
        self.api = api
    }

    func createCall(chatId: String, kind: APICallKind, clientCallId: String) async throws -> APICall {
        try await api.createCall(chatId: chatId, kind: kind, clientCallId: clientCallId)
    }

    func fetchCall(id: String) async throws -> APICall {
        try await api.call(id: id)
    }

    func acceptCall(id: String) async throws -> APICall {
        try await api.acceptCall(id: id)
    }

    func rejectCall(id: String, reason: String?) async throws -> APICall {
        try await api.rejectCall(id: id, reason: reason)
    }

    func cancelCall(id: String) async throws -> APICall {
        try await api.cancelCall(id: id)
    }

    func endCall(id: String) async throws -> APICall {
        try await api.endCall(id: id)
    }

    func callHistory(before: String?, limit: Int) async throws -> APICallHistoryPage {
        try await api.callHistory(before: before, limit: limit)
    }

    func createDirectChat(peerId: String) async throws -> APIChat {
        try await api.createDirectChat(peerId: peerId)
    }
}
