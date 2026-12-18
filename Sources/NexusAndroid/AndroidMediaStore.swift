//
//  AndroidMediaStore.swift
//  NexusAndroid
//
//  Исходящие файлы ждут отправки в outbox, входящие скачиваются в кэш и
//  расшифровываются только на этом устройстве. Формат и криптография — общие
//  с iOS (`NXMediaCipher`), отличается только хранение: на iOS кэш лежит в
//  Caches, здесь — в каталоге приложения, потому что Swift Foundation на
//  Android не гарантирует, что Caches не вычистят между кадрами записи.
//

import Foundation
import NexusCore

final class AndroidMediaStore {
    static let shared = AndroidMediaStore()

    private var api: APIClient?
    private var tasks: [String: Task<URL, Error>] = [:]
    private let cacheDirectory: URL
    let outboxDirectory: URL

    private init() {
        let root = (try? NexusPaths.appDirectory())
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        cacheDirectory = root.appendingPathComponent("media-cache", isDirectory: true)
        outboxDirectory = root.appendingPathComponent("outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outboxDirectory, withIntermediateDirectories: true)
    }

    func attach(_ api: APIClient) {
        self.api = api
    }

    func outboxURL(name: String) -> URL {
        let ext = (name as NSString).pathExtension.lowercased()
            .filter { $0.isLetter || $0.isNumber }
        let suffix = ext.isEmpty ? "bin" : String(ext.prefix(8))
        return outboxDirectory.appendingPathComponent("\(UUID().uuidString).\(suffix)")
    }

    func cipherURL(mediaId: String) -> URL {
        outboxDirectory.appendingPathComponent("\(mediaId).nxmf")
    }

    func cacheURL(for media: NXMedia) -> URL {
        cacheDirectory.appendingPathComponent("\(media.mediaId).\(media.fileExtension)")
    }

    func downloadedURL(_ media: NXMedia) -> URL? {
        let url = cacheURL(for: media).standardizedFileURL
        guard tasks[media.mediaId] == nil,
              url.deletingLastPathComponent().path == cacheDirectory.standardizedFileURL.path,
              !media.mediaId.contains("/"), !media.fileExtension.contains("/") else { return nil }
        return url
    }

    func cachedFile(for media: NXMedia) -> URL? {
        // Своё же отправленное сообщение показываем из outbox, не скачивая
        // файл обратно: он уже расшифрован на этом устройстве.
        if let path = media.localPath, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        let url = cacheURL(for: media)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func file(for media: NXMedia) async throws -> URL {
        if let cached = cachedFile(for: media) { return cached }
        if let existing = tasks[media.mediaId] {
            return try await existing.value
        }
        let task = Task<URL, Error> { [weak self] in
            guard let self else { throw NXMediaError.missingFile }
            return try await self.download(media)
        }
        tasks[media.mediaId] = task
        defer { tasks[media.mediaId] = nil }
        return try await task.value
    }

    func adopt(_ source: URL, for media: NXMedia) {
        let destination = cacheURL(for: media)
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            NexusLog.error("media adopt: \(error.localizedDescription)")
        }
    }

    func removeOutbox(_ path: String?) {
        guard let path, !path.isEmpty else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    private func download(_ media: NXMedia) async throws -> URL {
        guard let api, let attachment = media.attachmentId else {
            throw NXMediaError.missingFile
        }
        let encrypted = try await api.downloadAttachment(id: attachment)
        defer { try? FileManager.default.removeItem(at: encrypted) }

        let destination = cacheURL(for: media)
        let mediaId = media.mediaId
        let key = media.key
        let prefix = media.noncePrefix
        let expected = media.cipherSHA256
        try await Task.detached(priority: .userInitiated) {
            if !expected.isEmpty {
                let actual = try NXMediaCipher.sha256(fileAt: encrypted)
                guard actual == expected else { throw NXMediaError.hashMismatch }
            }
            try NXMediaCipher.decrypt(fileAt: encrypted, mediaId: mediaId,
                                      key: key, noncePrefix: prefix, to: destination)
        }.value
        return destination
    }
}

// MARK: - Заготовки файлов

/// Собирает `NXMediaDraft` из байтов, выбранных в галерее, или из файла,
/// который только что записал диктофон. Размеры и миниатюра считаются здесь
/// же: дескриптор должен быть готов до шифрования, иначе получатель увидит
/// пустой пузырь.
enum NXMediaDrafts {
    static func photo(data: Data, name: String = "Фото.jpg") -> NXMediaDraft? {
        guard let jpeg = NXImageTools.fullJPEG(from: data, maxDimension: Int(NXMediaLimits.imageMaxDimension)),
              let size = NXImageTools.dimensions(of: jpeg) else { return nil }
        let url = AndroidMediaStore.shared.outboxURL(name: name)
        do {
            try jpeg.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        let thumb = NXImageTools.thumbnail(from: jpeg,
                                           maxDimension: 320,
                                           limit: NXMediaLimits.thumbnailBytes)
        return NXMediaDraft(kind: .photo, name: name, mime: "image/jpeg", localURL: url,
                            width: size.width, height: size.height,
                            duration: nil, waveform: nil, thumbnail: thumb)
    }

    static func sticker(data: Data) -> NXMediaDraft? {
        guard let png = NXImageTools.squarePNG(from: data, side: 512) else { return nil }
        let url = AndroidMediaStore.shared.outboxURL(name: "Стикер.png")
        do {
            try png.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        let thumb = NXImageTools.thumbnailPNG(from: png,
                                              maxDimension: 240,
                                              limit: NXMediaLimits.thumbnailBytes)
            ?? NXImageTools.thumbnail(from: png,
                                      maxDimension: 320,
                                      limit: NXMediaLimits.thumbnailBytes)
        return NXMediaDraft(kind: .sticker, name: "Стикер.png", mime: "image/png", localURL: url,
                            width: 512, height: 512,
                            duration: nil, waveform: nil, thumbnail: thumb)
    }

    /// Документ уже лежит в outbox: его перенёс туда выбор файла. Ни размеры,
    /// ни миниатюра не нужны — пузырь рисует иконку по расширению и размер,
    /// а содержимое шифруется как есть, без перекодирования.
    static func document(file: URL, name: String, mime: String) -> NXMediaDraft? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return NXMediaDraft(kind: .document, name: name, mime: mime, localURL: file,
                            width: nil, height: nil, duration: nil,
                            waveform: nil, thumbnail: nil)
    }

    static func voice(file: URL, duration: Double, waveform: [Int]) -> NXMediaDraft? {        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return NXMediaDraft(kind: .voice, name: "Голосовое.m4a", mime: "audio/mp4",
                            localURL: file, width: nil, height: nil,
                            duration: duration, waveform: waveform, thumbnail: nil)
    }

    /// Кружок уже лежит в outbox: его записала CameraX. Здесь только
    /// метаданные и квадратная миниатюра — без повторного перекодирования.
    static func videoNote(file: URL, duration: Double) -> NXMediaDraft? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard let meta = NXVideoTools.metadata(for: file, square: true) else { return nil }
        let seconds = duration > 0 ? duration : meta.duration
        return NXMediaDraft(kind: .videoNote, name: "Видеосообщение.mp4", mime: "video/mp4",
                            localURL: file, width: meta.width, height: meta.height,
                            duration: seconds, waveform: nil, thumbnail: meta.thumbnail)
    }
}
