//
//  MediaStore.swift
//  NEXUS
//
//  Исходящие файлы ждут отправки в outbox, входящие скачиваются в кэш и
//  расшифровываются только на этом устройстве. Кэш лежит в Caches: iOS может
//  удалить его при нехватке места, а исходники остаются в outbox до отправки.
//

import Foundation
import UIKit

enum MediaOutbox {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nexus", isDirectory: true)
            .appendingPathComponent("outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    static func url(for name: String) -> URL {
        let ext = (name as NSString).pathExtension.lowercased()
            .filter { $0.isLetter || $0.isNumber }
        let suffix = ext.isEmpty ? "bin" : String(ext.prefix(8))
        return directory.appendingPathComponent("\(UUID().uuidString).\(suffix)")
    }

    static func cipherURL(mediaId: String) -> URL {
        directory.appendingPathComponent("\(mediaId).nxmf")
    }

    static func copy(from source: URL, name: String) throws -> URL {
        let destination = url(for: name)
        try FileManager.default.copyItem(at: source, to: destination)
        protect(destination)
        return destination
    }

    static func move(from source: URL, name: String) throws -> URL {
        let destination = url(for: name)
        try FileManager.default.moveItem(at: source, to: destination)
        protect(destination)
        return destination
    }

    static func remove(_ path: String?) {
        guard let path, !path.isEmpty else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    static func protect(_ url: URL) {
        let attributes: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]
        try? FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
    }

    /// Deletes files that no pending message references. Called at launch so a
    /// crash between picking a file and sending it does not leak storage.
    static func clean(keeping: Set<String>) {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) else { return }
        for item in items where !keeping.contains(item.path) {
            try? FileManager.default.removeItem(at: item)
        }
    }
}

@MainActor
final class MediaStore: ObservableObject {
    static let shared = MediaStore()

    /// 0…1 while a download/decrypt runs. Uploads have their own progress on
    /// the message, because they belong to the outbox rather than the cache.
    @Published private(set) var progress: [String: Double] = [:]

    private var api: APIClient?
    private var tasks: [String: Task<URL, Error>] = [:]
    private let directory: URL

    init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nexus-media", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.directory = base
    }

    func attach(_ api: APIClient) {
        self.api = api
    }

    func cachedFile(for media: NXMedia) -> URL? {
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

    /// A file this device sent can be shown immediately: move the plaintext
    /// from the outbox into the cache instead of downloading it back.
    func adopt(_ source: URL, for media: NXMedia) {
        let destination = cacheURL(for: media)
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: source, to: destination)
            MediaOutbox.protect(destination)
        } catch {
            NexusLog.error("media adopt: \(error.localizedDescription)")
        }
    }

    func cacheURL(for media: NXMedia) -> URL {
        directory.appendingPathComponent("\(media.mediaId).\(media.fileExtension)")
    }

    func clear() {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) else { return }
        for item in items { try? FileManager.default.removeItem(at: item) }
    }

    func bytes() -> Int64 {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return items.reduce(into: Int64(0)) { total, item in
            let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
    }

    private func download(_ media: NXMedia) async throws -> URL {
        guard let api, let attachment = media.attachmentId else {
            throw NXMediaError.missingFile
        }
        progress[media.mediaId] = 0.05
        defer { progress[media.mediaId] = nil }
        let encrypted = try await api.downloadAttachment(id: attachment)
        defer { try? FileManager.default.removeItem(at: encrypted) }
        progress[media.mediaId] = 0.45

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
        progress[media.mediaId] = 1
        return destination
    }
}
