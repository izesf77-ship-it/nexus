//
//  MLSChat.swift
//  Nexus
//
//  Правила переписки поверх MLS: когда создавать группу, кого и как добавлять,
//  как упаковывать текст и как разбирать входящее. Всё это не зависит от UI и
//  от платформы, поэтому живёт в общем слое и используется обоими клиентами.
//
//  Ключевое свойство: порядок и содержимое конвертов здесь ровно те же, что
//  отправляет iOS. Сервер не знает о платформе ничего, а собеседник получает
//  обычный MLS-конверт — поэтому iPhone и Android читают друг друга.
//

import Foundation

/// Ошибки уровня переписки, а не криптоядра.
enum ChatCryptoError: LocalizedError {
    case cryptoUnavailable
    case noPeer
    case groupNotReady(String)
    case encryptFailed
    case decryptFailed

    var errorDescription: String? {
        switch self {
        case .cryptoUnavailable: return "Криптоядро недоступно"
        case .noPeer: return "У диалога нет собеседника"
        case .groupNotReady(let detail): return "Группа не готова: \(detail)"
        case .encryptFailed: return "Не удалось зашифровать сообщение"
        case .decryptFailed: return "Сообщение не расшифровывается этим устройством"
        }
    }
}

/// Шифрование и расшифровка переписки. Не хранит состояние UI: только
/// криптоядро и API.
final class MLSChat {
    private let api: APIClient
    private let crypto: CryptoBridge
    private let userId: String

    init(api: APIClient, crypto: CryptoBridge, userId: String) {
        self.api = api
        self.crypto = crypto
        self.userId = userId
    }

    // MARK: - Группа

    private func groupIsUsable(_ chatId: String) -> Bool {
        crypto.epoch(groupId: chatId) != nil && crypto.members(groupId: chatId).count >= 2
    }

    /// Готовит группу к отправке. Для диалога это «создать и позвать
    /// собеседника», для группового чата — «догнать ростер». Создавать группу
    /// вправе только владелец или админ: параллельная группа с другими ключами
    /// сделала бы переписку нечитаемой у обеих сторон.
    func ensureGroup(for chat: APIChat) async throws {
        if chat.type == "group" {
            try await ensureGroupRoster(chat)
            return
        }
        if groupIsUsable(chat.id) { return }

        if crypto.epoch(groupId: chat.id) == nil {
            guard crypto.createGroup(chat.id) else {
                throw ChatCryptoError.groupNotReady("create_group: \(CryptoBridge.lastError())")
            }
        }

        guard let peerId = chat.peer?.id else { throw ChatCryptoError.noPeer }
        let keyPackage = try await api.keyPackage(userId: peerId)
        guard let addition = crypto.addMember(groupId: chat.id, keyPackage: keyPackage) else {
            throw ChatCryptoError.groupNotReady("add_member: \(CryptoBridge.lastError())")
        }
        _ = try await api.sendEnvelope(
            chatId: chat.id,
            clientMsgId: UUID().uuidString.lowercased(),
            type: "mls_commit",
            payload: CommitPayload(commit: addition.commit.base64EncodedString(),
                                   welcome: addition.welcome.base64EncodedString())
        )
        guard groupIsUsable(chat.id) else {
            throw ChatCryptoError.groupNotReady("собеседник не попал в группу")
        }
    }

    private func ensureGroupRoster(_ chat: APIChat) async throws {
        let manager = chat.myRole == "owner" || chat.myRole == "admin"
        if crypto.epoch(groupId: chat.id) == nil {
            guard manager else {
                throw ChatCryptoError.groupNotReady("ждём приглашения в группу")
            }
            guard crypto.createGroup(chat.id) else {
                throw ChatCryptoError.groupNotReady("create_group: \(CryptoBridge.lastError())")
            }
        }
        let expected = max(chat.memberCount ?? 0, 1)
        if crypto.members(groupId: chat.id).count >= expected { return }
        guard manager else { return }

        let roster = try await api.chatMembers(chatId: chat.id)
        let known = Set(crypto.memberLeaves(groupId: chat.id).map(\.identity))
        for member in roster where member.userId != userId {
            let devices = Set(member.deviceIds ?? [])
            if !devices.isDisjoint(with: known) { continue }
            guard let kp = try? await api.keyPackageWithDevice(userId: member.userId),
                  !known.contains(kp.deviceId),
                  let addition = crypto.addMember(groupId: chat.id, keyPackage: kp.package) else { continue }
            _ = try await api.sendEnvelope(
                chatId: chat.id,
                clientMsgId: UUID().uuidString.lowercased(),
                type: "mls_commit",
                payload: CommitPayload(commit: addition.commit.base64EncodedString(),
                                       welcome: addition.welcome.base64EncodedString())
            )
        }
    }

    // MARK: - Отправка

    /// Шифрует и отправляет текст. Возвращает подтверждённую строку, чтобы
    /// экран заменил ею «часики» даже если ответ сервера пришёл с опозданием.
    ///
    /// `forwardedFrom` едет внутри конверта: сервер не должен знать даже того,
    /// что сообщение переслано, поэтому подпись «Переслано от …» — это часть
    /// шифротекста, а не поле в запросе.
    func send(text: String, to chat: APIChat, replyTo: String? = nil,
              forwardedFrom: String? = nil,
              forwardedVerified: Bool? = nil) async throws -> SendResult {
        try await ensureGroup(for: chat)
        let payload = NXMessagePayload(text: text, media: nil,
                                       forwardedFrom: forwardedFrom,
                                       forwardedVerified: forwardedVerified)
        let plaintext = try JSONEncoder().encode(payload)
        guard let ciphertext = crypto.encrypt(groupId: chat.id, plaintext: plaintext) else {
            throw ChatCryptoError.encryptFailed
        }
        return try await api.sendEnvelope(
            chatId: chat.id,
            clientMsgId: UUID().uuidString.lowercased(),
            type: "mls_application",
            payload: CiphertextPayload(ciphertextHex: ciphertext.hexString),
            replyTo: replyTo
        )
    }

    /// Медиа едет тем же MLS-конвертом, что и текст: сервер видит только
    /// шифротекст, а ключ файла лежит внутри дескриптора. `clientMsgId`
    /// приходит снаружи, чтобы оптимистичный пузырь и подтверждение сервера
    /// были одной строкой, а не двумя.
    func send(media: NXMedia, text: String, to chat: APIChat,
              replyTo: String? = nil, clientMsgId: String) async throws -> SendResult {
        try await ensureGroup(for: chat)
        let payload = NXMessagePayload(text: text.isEmpty ? nil : text, media: media.wire)
        let plaintext = try JSONEncoder().encode(payload)
        guard let ciphertext = crypto.encrypt(groupId: chat.id, plaintext: plaintext) else {
            throw ChatCryptoError.encryptFailed
        }
        return try await api.sendEnvelope(
            chatId: chat.id,
            clientMsgId: clientMsgId,
            type: "mls_application",
            payload: CiphertextPayload(ciphertextHex: ciphertext.hexString),
            replyTo: replyTo
        )
    }

    /// Правка перешифровывает текст и заменяет конверт той же строки. Сервер
    /// проверяет авторство, но содержимого не видит: новая версия — такой же
    /// MLS-конверт, как и первая.
    func edit(text: String, messageId: String, in chat: APIChat) async throws -> APIMessage {
        try await ensureGroup(for: chat)
        let payload = NXMessagePayload(text: text, media: nil)
        let plaintext = try JSONEncoder().encode(payload)
        guard let ciphertext = crypto.encrypt(groupId: chat.id, plaintext: plaintext) else {
            throw ChatCryptoError.encryptFailed
        }
        return try await api.editMessage(chatId: chat.id,
                                         messageId: messageId,
                                         payload: CiphertextPayload(ciphertextHex: ciphertext.hexString))
    }

    // MARK: - Приём

    /// Разбирает страницу истории: сначала двигает epoch по commit/welcome,
    /// потом расшифровывает текст. Порядок важен — сообщение до commit'а
    /// относится к прежней эпохе и не откроется.
    func decode(_ items: [APIMessage], chat: APIChat) -> [ChatMessage] {
        var output: [ChatMessage] = []
        for item in items {
            switch item.type {
            case "mls_commit":
                applyCommit(item, chatId: chat.id)
            case "mls_application":
                if let message = decodeText(item, chatId: chat.id) {
                    output.append(message)
                }
            default:
                continue
            }
        }
        return output.sorted { $0.seq < $1.seq }
    }

    private func applyCommit(_ item: APIMessage, chatId: String) {
        let commit = item.payload["commit"]?.stringValue.flatMap { Data(base64Encoded: $0) }
        let welcome = item.payload["welcome"]?.stringValue.flatMap { Data(base64Encoded: $0) }

        if crypto.epoch(groupId: chatId) == nil {
            guard let welcome else {
                NexusLog.error("mls_commit без welcome для устройства без группы")
                return
            }
            if !crypto.joinGroup(groupId: chatId, welcome: welcome) {
                NexusLog.error("join_group: \(CryptoBridge.lastError())")
            }
            return
        }
        if let commit {
            _ = crypto.process(groupId: chatId, message: commit)
        }
    }

    private func decodeText(_ item: APIMessage, chatId: String) -> ChatMessage? {
        guard let hex = item.payload["ciphertext_hex"]?.stringValue,
              let data = Data(hexString: hex),
              let processed = crypto.process(groupId: chatId, message: data),
              processed.0 == 0
        else { return nil }

        // Версия 2 — JSON-конверт, версия 1 — голый UTF-8. Текст, случайно
        // начинающийся с "{", не должен исчезнуть: не разобрался как JSON —
        // читаем как строку.
        var text = ""
        var forwarded: String?
        var forwardedVerified: Bool?
        var media: NXMedia?
        if let payload = try? JSONDecoder().decode(NXMessagePayload.self, from: processed.1),
           payload.v >= 2, payload.text != nil || payload.media != nil {
            text = payload.text ?? ""
            forwarded = payload.forwardedFrom
            forwardedVerified = payload.forwardedVerified
            media = payload.media.map(NXMedia.init(wire:))
        } else if let raw = String(data: processed.1, encoding: .utf8) {
            text = raw
        } else {
            return nil
        }

        return ChatMessage(id: item.id,
                           chatId: chatId,
                           seq: item.chatSeq,
                           senderId: item.senderId,
                           text: text,
                           createdAt: DateParsing.date(from: item.createdAt) ?? Date(),
                           status: .sent,
                           media: media,
                           replyTo: item.replyTo,
                           editedAt: item.editedAt.flatMap { DateParsing.date(from: $0) },
                           reactions: item.reactions,
                           forwardedFrom: forwarded,
                           forwardedVerified: forwardedVerified)
    }
}
