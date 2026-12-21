import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(NexusCore)
import NexusCore
#endif

/// Keep a playing file alive even after it leaves the two-entry replay cache.
final class FeedClipFile: Sendable {
    let url: URL
    init(_ url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// The feed API serves whole public MP4 files, without range requests or a
/// separate poster. A visible cell and its player share one download.
actor FeedClipCache {
    static let shared = FeedClipCache()
    private var clips: [(URL, FeedClipFile)] = []
    private var posters: [(URL, Data)] = []
    private var transfers: [URL: Task<FeedClipFile, Error>] = [:]

    static func source(_ path: String, base: URL) -> URL? {
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL,
              url.scheme?.lowercased() == "https", url.host != nil,
              url.host?.lowercased() == base.host?.lowercased(), url.port == base.port,
              url.user == nil, url.password == nil, url.path.hasPrefix("/v1/feed/media/") else { return nil }
        return url
    }

    func cached(_ url: URL) -> FeedClipFile? {
        guard let item = clips.first(where: { $0.0 == url }),
              FileManager.default.fileExists(atPath: item.1.url.path) else { return nil }
        return item.1
    }

    func file(_ url: URL, preview: Bool = false) async throws -> FeedClipFile {
        // Leave capacity for an explicit tap. Scrolling past queued cells
        // cancels them before any bytes are requested.
        while preview && transfers.count >= 2 && transfers[url] == nil {
            try await Task.sleep(nanoseconds: 120_000_000)
        }
        try Task.checkCancellation()
        if let clip = cached(url) { return clip }
        if let active = transfers[url] { return try await active.value }
        let task = Task.detached(priority: preview ? .utility : .userInitiated) {
            try await Self.download(url)
        }
        transfers[url] = task
        defer { transfers[url] = nil }
        let clip = try await task.value
        clips.removeAll { $0.0 == url }
        clips.insert((url, clip), at: 0)
        if clips.count > 2 { clips.removeLast() }
        return clip
    }

    func frame(_ url: URL, extract: @Sendable (URL) async -> Data?) async -> Data? {
        if let hit = posters.first(where: { $0.0 == url }) { return hit.1 }
        do {
            try await Task.sleep(nanoseconds: 320_000_000)
            let clip = try await file(url, preview: true)
            try Task.checkCancellation()
            defer { withExtendedLifetime(clip) {} }
            guard let data = await extract(clip.url), !data.isEmpty, data.count <= 1024 * 1024 else { return nil }
            posters.removeAll { $0.0 == url }
            posters.insert((url, data), at: 0)
            if posters.count > 36 { posters.removeLast() }
            return data
        } catch { return nil }
    }

    private static func download(_ url: URL) async throws -> FeedClipFile {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        let (temp, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = http.url, finalURL.host == url.host, finalURL.scheme == url.scheme,
              let bytes = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              bytes > 0, bytes <= FeedVideoDraft.maximum else { throw URLError(.badServerResponse) }
        let local = FileManager.default.temporaryDirectory
            .appendingPathComponent("nx-feed-" + UUID().uuidString).appendingPathExtension("mp4")
        try FileManager.default.moveItem(at: temp, to: local)
        return FeedClipFile(local)
    }
}
