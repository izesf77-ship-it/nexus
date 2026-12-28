//
//  SessionMedia.swift
//  NexusAndroid
//
//  Отправка медиа: фото, стикеры, голосовые и видеосообщения. Логика та же,
//  что на iOS: файл шифруется в NXMF, едет чанками, а ключ и миниатюра
//  уходят получателю внутри MLS-конверта. Отличие одно — источник файла:
//  на iOS это PhotosPicker и AVFoundation, здесь — галерея Android и
//  MediaRecorder.
//

import Foundation
import NexusCore

extension Session {
    /// Отправляет уже подготовленные файлы. Каждый — отдельным сообщением,
    /// подпись ставится на первое: так же ведёт себя iOS-клиент, и так
    /// альбом из десяти фото не превращается в десять одинаковых подписей.
    @MainActor public func sendMedia(_ drafts: [NXMediaDraft], caption: String = "",
                          stickerPack: NXStickerPackRef? = nil, onQueued: (() -> Void)? = nil) async {
        guard let open = openChat, let core = self.chat, !drafts.isEmpty else { return }
        // Медиа — такое же первое реальное действие, как текст: только здесь
        // черновик превращается в серверный чат (и MLS-группу).
        guard let chat = await canonicalChatForAction(open),
              phase == .signedIn, self.chat === core else { return }
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)

        for (index, draft) in drafts.enumerated() {
            guard phase == .signedIn, self.chat === core else { return }
            let clientMsgId = UUID().uuidString.lowercased()
            let text = index == 0 ? trimmed : ""
            let media = NXMedia(mediaId: UUID().uuidString.lowercased(),
                                kind: draft.kind,
                                name: draft.name,
                                mime: draft.mime,
                                size: draft.size,
                                width: draft.width,
                                height: draft.height,
                                duration: draft.duration,
                                waveform: draft.waveform,
                                thumbnail: draft.thumbnail,
                                localPath: draft.localURL.path)
            let pending = ChatMessage(id: clientMsgId,
                                      chatId: chat.id,
                                      seq: Int64.max,
                                      senderId: me?.id ?? "",
                                      text: text,
                                      createdAt: Date(),
                                      status: .sending,
                                      media: media,
                                      uploadProgress: 0,
                                      stickerPack: stickerPack)
            localOutbox.enqueue(pending, in: chat.id)
            if openChat?.id == chat.id || openChat?.id == open.id {
                messages.append(pending)
                if index == 0 { onQueued?() }
            }
            NexusDiagnostics.record(.messageSendStarted, fields: [
                .chatID: chat.id,
                .clientMessageID: clientMsgId,
                .kind: "media",
                .transport: "rest",
            ])

            // Track the upload as a task so a bubble can cancel it, and keep
            // the same code path for a later retry of a failed bubble.
            let task = Task<Void, Never> {
                await self.transmitMedia(clientMsgId: clientMsgId,
                                         text: text,
                                         initial: media,
                                         chat: chat,
                                         core: core,
                                         stickerPack: stickerPack)
            }
            uploadTasks[clientMsgId] = task
            await task.value
        }
    }

    /// Uploads one already-created pending media message and sends its MLS
    /// descriptor. Separated from `sendMedia` so retry reuses the same client
    /// message id and never creates a duplicate bubble.
    @MainActor private func transmitMedia(clientMsgId: String,
                               text: String,
                               initial: NXMedia,
                               chat: APIChat,
                               core: MLSChat,
                               stickerPack: NXStickerPackRef?) async {
        defer { uploadTasks[clientMsgId] = nil }
        var media = initial
        do {
            try Task.checkCancellation()
            if media.attachmentId == nil {
                media = try await upload(media, chat: chat, clientMsgId: clientMsgId)
            }
            try Task.checkCancellation()
            guard phase == .signedIn, self.chat === core else { return }
            let result = try await core.send(media: media, text: text, to: chat,
                                             clientMsgId: clientMsgId,
                                             stickerPack: stickerPack)
            guard phase == .signedIn, self.chat === core else { return }
            guard localOutbox.remove(clientMsgId, in: chat.id) != nil else { return }
            // Отправленный файл уже лежит расшифрованным: переносим его
            // из outbox в кэш, чтобы пузырь не скачивал сам себя.
            if let path = media.localPath {
                try Task.checkCancellation()
                AndroidMediaStore.shared.adopt(URL(fileURLWithPath: path), for: media)
                media.localPath = nil
            }
            AndroidMediaStore.shared.removeOutbox(media.cipherPath)
            let confirmed = ChatMessage(id: result.messageId,
                                        chatId: chat.id,
                                        seq: result.chatSeq,
                                        senderId: me?.id ?? "",
                                        text: text,
                                        createdAt: Date(),
                                        status: .sent,
                                        media: media,
                                        stickerPack: stickerPack)
            if openChat?.id == chat.id {
                NXMessageActions.confirm(confirmed, replacing: clientMsgId, in: &messages)
            }
            // Своё медиа-сообщение MLS повторно не расшифрует: дескриптор
            // файла (включая ключ медиа) должен пережить перезапуск в
            // кэше истории, иначе пузырь исчезнет из чата.
            upsertCached(confirmed, chatId: chat.id)
            NexusDiagnostics.record(.messageServerAccepted, fields: [
                .chatID: chat.id,
                .messageID: result.messageId,
                .clientMessageID: clientMsgId,
                .chatSeq: String(result.chatSeq),
                .httpStatus: result.duplicate == true ? "200" : "201",
                .duplicate: result.duplicate == true ? "true" : "false",
                .kind: "media",
                .transport: "rest",
            ])
        } catch {
            if Task.isCancelled {
                localOutbox.remove(clientMsgId, in: chat.id)
                if let index = messages.firstIndex(where: { $0.id == clientMsgId }) {
                    messages.remove(at: index)
                }
                if let uploadId = media.uploadId {
                    try? await api.abortUpload(uploadId: uploadId)
                }
                AndroidMediaStore.shared.removeOutbox(media.localPath)
                AndroidMediaStore.shared.removeOutbox(media.cipherPath)
                return
            }
            guard self.chat === core, phase == .signedIn else { return }
            updateOutgoing(clientMsgId, chatID: chat.id) {
                $0.status = .failed
                $0.uploadProgress = nil
            }
            if openChat?.id == chat.id { self.error = Session.describe(error) }
            NexusDiagnostics.error(.messageSendFailed, result: "failed", fields: [
                .chatID: chat.id,
                .clientMessageID: clientMsgId,
                .kind: "media",
                .transport: "rest",
                .errorClass: "send_failed",
            ])
        }
    }

    /// Cancels an in-flight upload from the bubble menu and removes the
    /// unsent message. The server-side partial upload is aborted.
    @MainActor public func cancelMediaMessage(_ message: ChatMessage) async {
        guard message.status == .sending, message.media != nil,
              let current = localOutbox.remove(message.id, in: message.chatId),
              let media = current.media else { return }
        uploadTasks[message.id]?.cancel()
        uploadTasks[message.id] = nil
        if openChat?.id == message.chatId {
            messages.removeAll { $0.id == message.id }
            error = nil
        }
        if let uploadId = media.uploadId {
            try? await api.abortUpload(uploadId: uploadId)
        }
        AndroidMediaStore.shared.removeOutbox(media.localPath)
        AndroidMediaStore.shared.removeOutbox(media.cipherPath)
    }

    /// Retries a failed media message with the same client message id, media
    /// key and local outbox file. The bubble becomes "sending" again instead of
    /// creating a second message.
    @MainActor public func retryMediaMessage(_ message: ChatMessage) async {
        guard phase == .signedIn, message.status == .failed, let media = message.media,
              let open = openChat else { return }
        guard let target = await canonicalChatForAction(open), let core = chat else { return }
        guard openChat?.id == target.id, uploadTasks[message.id] == nil,
              let index = NXMessageActions.retryIndex(message.id, in: messages, chatID: target.id, owner: me?.id) else { return }
        let retryMedia = messages[index].media ?? media
        updateOutgoing(message.id, chatID: target.id) {
            $0.status = .sending
            $0.uploadProgress = 0
        }
        error = nil
        let task = Task<Void, Never> {
            await self.transmitMedia(clientMsgId: message.id,
                                     text: message.text,
                                     initial: retryMedia,
                                     chat: target,
                                     core: core,
                                     stickerPack: message.stickerPack)
        }
        uploadTasks[message.id] = task
        await task.value
    }

    public func sendPhoto(data: Data) async {
        guard let draft = NXMediaDrafts.photo(data: data) else {
            error = "Не удалось прочитать изображение"
            return
        }
        await sendMedia([draft])
    }

    public func sendSticker(data: Data, pack: AndroidStickerPack? = nil) async {
        guard let draft = NXMediaDrafts.sticker(data: data) else {
            error = "Не удалось прочитать стикер"
            return
        }
        let ref = await stickerPackRef(for: pack)
        await sendMedia([draft], stickerPack: ref)
    }

    /// Документ любого типа. Файл уже в outbox, имя и MIME пришли от
    /// системного выбора файла: пересылается как есть, без перекодирования.
    public func sendDocument(file: URL, name: String, mime: String) async {
        guard let draft = NXMediaDrafts.document(file: file, name: name, mime: mime) else {
            error = "Файл не читается"
            return
        }
        await sendMedia([draft])
    }

    public func sendVoice(file: URL, duration: Double, waveform: [Int]) async {        guard let draft = NXMediaDrafts.voice(file: file, duration: duration, waveform: waveform) else {
            error = "Запись не сохранилась"
            return
        }
        await sendMedia([draft])
    }

    /// Кружок: файл пишет CameraX, дескриптор собирается здесь же, чтобы
    /// отправить его одним сообщением с миниатюрой и длительностью.
    public func sendVideoNote(file: URL, duration: Double) async {
        guard let draft = NXMediaDrafts.videoNote(file: file, duration: duration) else {
            error = "Видео не сохранилось"
            return
        }
        await sendMedia([draft])
    }

    /// Файл сообщения для показа. Скачивает и расшифровывает только если
    /// этого ещё не сделал: повторный тап по пузырю не должен тянуть блоб.
    public func mediaFile(for media: NXMedia) async throws -> URL {
        try await AndroidMediaStore.shared.file(for: media)
    }

    /// Read the original cache file without moving it. Each destination gets its
    /// own upload, message ID, media key and nonce prefix.
    func forwardMedia(_ source: NXMedia, message: ChatMessage, to target: APIChat,
                      author: String, verified: Bool) async throws {
        guard let core = chat, let owner = me?.id else { throw CancellationError() }
        let file = try await mediaFile(for: source)
        try Task.checkCancellation()
        guard me?.id == owner, phase == .signedIn else { throw CancellationError() }
        var media = source.newForward(localFile: file)
        let clientID = UUID().uuidString.lowercased()
        let store = AndroidMediaStore.shared
        let encrypted = store.cipherURL(mediaId: media.mediaId)
        defer { store.removeOutbox(encrypted.path) }
        media = try await upload(media, chat: target, clientMsgId: clientID)
        try Task.checkCancellation()
        guard me?.id == owner, phase == .signedIn else { throw CancellationError() }
        let result = try await core.send(media: media, text: message.text, to: target,
                                         clientMsgId: clientID, forwardedFrom: author,
                                         forwardedVerified: verified, stickerPack: message.stickerPack)
        guard me?.id == owner else { return }
        media.localPath = nil
        media.cipherPath = nil
        media.uploadId = nil
        let confirmed = ChatMessage(id: result.messageId, chatId: target.id, seq: result.chatSeq,
                                    senderId: owner, text: message.text, createdAt: Date(),
                                    status: .sent, media: media, forwardedFrom: author,
                                    forwardedVerified: verified, stickerPack: message.stickerPack)
        upsertCached(confirmed, chatId: target.id)
        if openChat?.id == target.id { messages.append(confirmed) }
    }

    // MARK: - Загрузка

    private func upload(_ initial: NXMedia, chat: APIChat, clientMsgId: String) async throws -> NXMedia {
        var media = initial
        guard let localPath = media.localPath,
              FileManager.default.fileExists(atPath: localPath) else {
            throw NXMediaError.missingFile
        }
        if media.key.count != 32 || media.noncePrefix.count != 4 {
            media.key = NXMediaCipher.randomKey()
            media.noncePrefix = NXMediaCipher.randomNoncePrefix()
        }

        let cipherURL = AndroidMediaStore.shared.cipherURL(mediaId: media.mediaId)
        if !FileManager.default.fileExists(atPath: cipherURL.path) || media.cipherSHA256.isEmpty {
            let plain = URL(fileURLWithPath: localPath)
            let mediaId = media.mediaId
            let key = media.key
            let prefix = media.noncePrefix
            let result = try await Task.detached(priority: .userInitiated) {
                try NXMediaCipher.encrypt(fileAt: plain, mediaId: mediaId, to: cipherURL,
                                          key: key, noncePrefix: prefix)
            }.value
            media.key = result.key
            media.noncePrefix = result.noncePrefix
            media.cipherSHA256 = result.sha256
            media.size = result.plaintextSize
            media.cipherPath = cipherURL.path
            await setProgress(clientMsgId, chatID: chat.id, media: media, value: 0.15)
        }

        var cipherSize: Int64 = 0
        if let attributes = try? FileManager.default.attributesOfItem(atPath: cipherURL.path),
           let number = attributes[.size] as? NSNumber {
            cipherSize = number.int64Value
        }
        guard cipherSize > 0 else { throw NXMediaError.emptyFile }
        let chunkSize = NXMediaLimits.chunkSize
        let total = Int((cipherSize + Int64(chunkSize) - 1) / Int64(chunkSize))
        var uploadId = media.uploadId
        var received = Set<Int>()

        if let existing = uploadId {
            let state: UploadState?
            do {
                state = try await api.uploadStatus(uploadId: existing)
            } catch let failure as APIError where failure.code == "not_found" {
                state = nil
            }
            switch state?.status {
            case "open":
                guard let state, state.size == cipherSize, state.chunkSize == chunkSize,
                      state.totalChunks == total else { throw NXMediaError.hashMismatch }
                received = Set(state.receivedChunks)
            case "complete":
                let receipt = try await api.completeUpload(uploadId: existing)
                try media.completeAttachment(id: receipt.attachmentId, storedBytes: receipt.size,
                                             storedDigest: receipt.sha256, encryptedBytes: cipherSize)
                await setProgress(clientMsgId, chatID: chat.id, media: media, value: 1)
                return media
            default:
                uploadId = nil
            }
        }

        if uploadId == nil {
            let started = try await api.initUpload(chatId: chat.id,
                                                   size: cipherSize,
                                                   chunkSize: chunkSize,
                                                   totalChunks: total,
                                                   sha256: media.cipherSHA256,
                                                   kind: media.kind.uploadKind)
            uploadId = started.uploadId
            media.uploadId = uploadId
            await setProgress(clientMsgId, chatID: chat.id, media: media, value: 0.15)
        }
        guard let uploadId else { throw NXMediaError.corrupt("сервер не выдал upload id") }

        for index in 1...total where !received.contains(index) {
            try Task.checkCancellation()
            let data = try readChunk(cipherURL, index: index, chunkSize: chunkSize)
            try await api.uploadChunk(uploadId: uploadId, index: index, data: data)
            await setProgress(clientMsgId, chatID: chat.id, media: media, value: 0.15 + 0.8 * Double(index) / Double(total))
        }

        let receipt = try await api.completeUpload(uploadId: uploadId)
        try media.completeAttachment(id: receipt.attachmentId, storedBytes: receipt.size,
                                     storedDigest: receipt.sha256, encryptedBytes: cipherSize)
        await setProgress(clientMsgId, chatID: chat.id, media: media, value: 1)
        return media
    }

    @MainActor private func setProgress(_ id: String, chatID: String, media: NXMedia, value: Double) {
        updateOutgoing(id, chatID: chatID) {
            $0.media = media
            $0.uploadProgress = value
        }
    }

    private func readChunk(_ url: URL, index: Int, chunkSize: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64((index - 1) * chunkSize))
        guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else {
            throw NXMediaError.corrupt("чанк \(index) не читается")
        }
        return data
    }
}
