//
//  FeedAPI.swift
//  NEXUS
//
//  Wire types and calls for NEXUS FEED. Shapes mirror internal/mvp/feed*.go:
//  snake_case keys, counters as integers, timestamps as RFC3339 strings.
//

import Foundation

struct FeedAuthor: Codable, Hashable, Identifiable {
    let id: String
    let username: String?
    let displayName: String
    let verified: Bool
    let avatarURL: String?
    let bannerURL: String?

    enum CodingKeys: String, CodingKey {
        case id, username, verified
        case displayName = "display_name"
        case avatarURL = "avatar_url"
        case bannerURL = "banner_url"
    }

    /// Сервер отдаёт username строкой, а не null, поэтому пустое значение
    /// здесь — это отсутствие username, а не «собака без имени».
    var handle: String {
        guard let username, !username.isEmpty else { return "" }
        return "@" + username
    }
}

struct FeedChannel: Codable, Hashable, Identifiable {
    let id: String
    let handle: String
    let title: String
    let description: String?
    let avatarURL: String?
    let verified: Bool
    let isPrivate: Bool

    enum CodingKeys: String, CodingKey {
        case id, handle, title, description, verified
        case avatarURL = "avatar_url"
        case isPrivate = "private"
    }
}

struct FeedMedia: Codable, Hashable, Identifiable {
    let id: String
    let kind: String
    let url: String
    let width: Int?
    let height: Int?
    let durationMS: Int?
    let alt: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, url, width, height, alt
        case durationMS = "duration_ms"
    }

    var isVideo: Bool { kind == "video" }

    /// `m:ss` для бейджа на постере. nil, если длительность неизвестна.
    var durationLabel: String? {
        guard let durationMS, durationMS > 0 else { return nil }
        let total = durationMS / 1000
        return String(format: "%d:%02d", total / 60, total % 60)
    }
    var aspectRatio: CGFloat {
        guard let width, let height, width > 0, height > 0 else { return 16.0 / 9.0 }
        return CGFloat(width) / CGFloat(height)
    }
}

/// A quoted post is a separate type on purpose: a struct that stored another
/// `FeedPost` would be infinitely sized, and the server never nests quotes
/// deeper than one level anyway.
struct FeedQuoted: Codable, Hashable, Identifiable {
    let id: String
    let body: String
    let author: FeedAuthor
    let channel: FeedChannel?
    let media: [FeedMedia]
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, body, author, channel, media
        case createdAt = "created_at"
    }
}

struct FeedPost: Codable, Hashable, Identifiable {
    let id: String
    let kind: String
    let body: String
    let author: FeedAuthor
    let channel: FeedChannel?
    let media: [FeedMedia]
    let topics: [String]?
    let linkURL: String?
    let createdAt: String
    let editedAt: String?
    var likeCount: Int
    var replyCount: Int
    var repostCount: Int
    var bookmarkCount: Int
    var liked: Bool
    var bookmarked: Bool
    var reposted: Bool
    var pinned: Bool
    let replyTo: String?
    let rootID: String?
    let depth: Int
    let repostOf: FeedQuoted?
    let reason: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, body, author, channel, media, topics, liked, bookmarked, reposted, pinned, depth, reason
        case linkURL = "link_url"
        case createdAt = "created_at"
        case editedAt = "edited_at"
        case likeCount = "like_count"
        case replyCount = "reply_count"
        case repostCount = "repost_count"
        case bookmarkCount = "bookmark_count"
        case replyTo = "reply_to"
        case rootID = "root_id"
        case repostOf = "repost_of"
    }

    var topicList: [String] { topics ?? [] }
}

struct FeedPage: Codable {
    let posts: [FeedPost]
    let nextCursor: String?
    let hasMore: Bool
    let mode: String?
    let sort: String?

    enum CodingKeys: String, CodingKey {
        case posts, mode, sort
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
    }
}

struct FeedPostList: Codable {
    let posts: [FeedPost]
    let nextBefore: String?

    enum CodingKeys: String, CodingKey {
        case posts
        case nextBefore = "next_before"
    }
}

struct FeedCommentPage: Codable {
    let comments: [FeedPost]
    let nextBefore: String?

    enum CodingKeys: String, CodingKey {
        case comments
        case nextBefore = "next_before"
    }
}

struct FeedPreferences: Codable {
    var interests: [String]
    var languages: [String]
    var recommendations: Bool
    var autoplay: String
}

struct FeedMediaUpload: Codable {
    let id: String
    let kind: String
    let url: String
    let width: Int?
    let height: Int?
}

struct FeedReactionResult: Codable {
    let liked: Bool?
    let likeCount: Int?
    let bookmarked: Bool?
    let bookmarkCount: Int?
    let reposted: Bool?
    let repostCount: Int?
    let changed: Bool?

    enum CodingKeys: String, CodingKey {
        case liked, bookmarked, reposted, changed
        case likeCount = "like_count"
        case bookmarkCount = "bookmark_count"
        case repostCount = "repost_count"
    }
}

struct FeedFollowResult: Codable {
    let following: Bool
    let followers: Int
}

struct FeedProfile: Codable {
    let id: String
    let username: String?
    let displayName: String
    let bio: String?
    let verified: Bool
    let followers: Int
    let following: Int
    let posts: Int
    let isFollowing: Bool
    let isMe: Bool
    let avatarURL: String?
    let bannerURL: String?
    let pinned: FeedPost?

    enum CodingKeys: String, CodingKey {
        case id, username, bio, verified, followers, following, posts, pinned
        case displayName = "display_name"
        case isFollowing = "is_following"
        case isMe = "is_me"
        case avatarURL = "avatar_url"
        case bannerURL = "banner_url"
    }
}

struct FeedChannelProfile: Codable {
    let id: String
    let handle: String
    let title: String
    let description: String
    let verified: Bool
    let isPrivate: Bool
    let followers: Int
    let posts: Int
    let isFollowing: Bool
    let isAdmin: Bool
    let isOwner: Bool

    enum CodingKeys: String, CodingKey {
        case id, handle, title, description, verified, followers, posts
        case isPrivate = "private"
        case isFollowing = "is_following"
        case isAdmin = "is_admin"
        case isOwner = "is_owner"
    }
}

struct FeedHashtag: Codable, Hashable, Identifiable {
    let tag: String
    let posts: Int
    var id: String { tag }
}

struct FeedSearchResult: Codable {
    let posts: [FeedPost]?
    let users: [FeedAuthor]?
    let channels: [FeedChannel]?
    let hashtags: [FeedHashtag]?
}

struct FeedTrend: Codable, Hashable, Identifiable {
    let tag: String
    let posts: Int
    let recent: Int
    var id: String { tag }
}

struct FeedTrends: Codable {
    let topics: [FeedTrend]
    let posts: [FeedPost]
}

private struct FeedEmpty: Encodable {}

extension APIClient {
    private func cursorQuery(_ cursor: String?) -> String {
        guard let cursor, !cursor.isEmpty,
              let encoded = cursor.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return ""
        }
        return "&cursor=" + encoded
    }

    func feedForYou(cursor: String?) async throws -> FeedPage {
        try await request("GET", "/v1/feed/for-you?limit=20" + cursorQuery(cursor),
                          body: Optional<FeedEmpty>.none)
    }

    func feedFollowing(sort: String, cursor: String?) async throws -> FeedPage {
        try await request("GET", "/v1/feed/following?limit=20&sort=" + sort + cursorQuery(cursor),
                          body: Optional<FeedEmpty>.none)
    }

    func feedBookmarks() async throws -> FeedPostList {
        try await request("GET", "/v1/feed/bookmarks", body: Optional<FeedEmpty>.none)
    }

    func feedPost(id: String) async throws -> FeedPost {
        try await request("GET", "/v1/feed/posts/" + id, body: Optional<FeedEmpty>.none)
    }

    func feedCreatePost(text: String,
                        mediaIDs: [String],
                        replyTo: String?,
                        quoteOf: String?,
                        channelID: String?,
                        topics: [String],
                        clientID: String) async throws -> FeedPost {
        struct Body: Encodable {
            let clientPostID: String
            let body: String
            let mediaIDs: [String]
            let replyTo: String?
            let quoteOf: String?
            let channelID: String?
            let topics: [String]
            let lang: String

            enum CodingKeys: String, CodingKey {
                case body, topics, lang
                case clientPostID = "client_post_id"
                case mediaIDs = "media_ids"
                case replyTo = "reply_to"
                case quoteOf = "quote_of"
                case channelID = "channel_id"
            }
        }
        return try await request("POST", "/v1/feed/posts", body: Body(
            clientPostID: clientID, body: text, mediaIDs: mediaIDs,
            replyTo: replyTo, quoteOf: quoteOf, channelID: channelID,
            topics: topics, lang: "ru"))
    }

    func feedUpdatePost(id: String, text: String) async throws -> FeedPost {
        struct Body: Encodable { let body: String }
        return try await request("PATCH", "/v1/feed/posts/" + id, body: Body(body: text))
    }

    func feedDeletePost(id: String) async throws {
        try await requestNoContent("DELETE", "/v1/feed/posts/" + id, body: Optional<FeedEmpty>.none)
    }

    func feedLike(id: String, add: Bool) async throws -> FeedReactionResult {
        try await request(add ? "POST" : "DELETE", "/v1/feed/posts/" + id + "/like",
                          body: Optional<FeedEmpty>.none)
    }

    func feedBookmark(id: String, add: Bool) async throws -> FeedReactionResult {
        try await request(add ? "POST" : "DELETE", "/v1/feed/posts/" + id + "/bookmark",
                          body: Optional<FeedEmpty>.none)
    }

    func feedRepost(id: String, add: Bool) async throws -> FeedReactionResult {
        try await request(add ? "POST" : "DELETE", "/v1/feed/posts/" + id + "/repost",
                          body: Optional<FeedEmpty>.none)
    }

    func feedPin(id: String, on: Bool) async throws {
        try await requestNoContent(on ? "POST" : "DELETE", "/v1/feed/posts/" + id + "/pin",
                                   body: Optional<FeedEmpty>.none)
    }

    func feedComments(id: String, before: String?) async throws -> FeedCommentPage {
        var path = "/v1/feed/posts/" + id + "/comments?limit=30"
        if let before, let encoded = before.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&before=" + encoded
        }
        return try await request("GET", path, body: Optional<FeedEmpty>.none)
    }

    func feedCreateComment(postID: String, text: String, clientID: String) async throws -> FeedPost {
        try await feedCreatePost(text: text, mediaIDs: [], replyTo: postID, quoteOf: nil,
                                 channelID: nil, topics: [], clientID: clientID)
    }

    func feedProfile(userID: String) async throws -> FeedProfile {
        try await request("GET", "/v1/feed/users/" + userID, body: Optional<FeedEmpty>.none)
    }

    func feedUserPosts(userID: String, tab: String, before: String?) async throws -> FeedPostList {
        var path = "/v1/feed/users/" + userID + "/posts?tab=" + tab
        if let before, let encoded = before.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&before=" + encoded
        }
        return try await request("GET", path, body: Optional<FeedEmpty>.none)
    }

    func feedFollow(userID: String, add: Bool) async throws -> FeedFollowResult {
        try await request(add ? "POST" : "DELETE", "/v1/feed/users/" + userID + "/follow",
                          body: Optional<FeedEmpty>.none)
    }

    func feedPreferences() async throws -> FeedPreferences {
        try await request("GET", "/v1/feed/preferences", body: Optional<FeedEmpty>.none)
    }

    func feedPutPreferences(interests: [String], recommendations: Bool, autoplay: String) async throws -> FeedPreferences {
        struct Body: Encodable {
            let interests: [String]
            let languages: [String]
            let recommendations: Bool
            let autoplay: String
        }
        return try await request("PUT", "/v1/feed/preferences", body: Body(
            interests: interests, languages: ["ru"], recommendations: recommendations, autoplay: autoplay))
    }

    func feedFeedback(targetType: String, targetID: String, kind: String, note: String? = nil) async throws {
        struct Body: Encodable {
            let targetType: String
            let targetID: String
            let kind: String
            let note: String?
            enum CodingKeys: String, CodingKey {
                case kind, note
                case targetType = "target_type"
                case targetID = "target_id"
            }
        }
        try await requestNoContent("POST", "/v1/feed/feedback",
                                   body: Body(targetType: targetType, targetID: targetID, kind: kind, note: note))
    }

    func feedSearch(query: String) async throws -> FeedSearchResult {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return FeedSearchResult(posts: [], users: [], channels: [], hashtags: [])
        }
        return try await request("GET", "/v1/feed/search?q=" + encoded, body: Optional<FeedEmpty>.none)
    }

    func feedTrends() async throws -> FeedTrends {
        try await request("GET", "/v1/feed/trends", body: Optional<FeedEmpty>.none)
    }

    func feedHashtag(_ tag: String) async throws -> FeedPostList {
        try await request("GET", "/v1/feed/hashtags/" + tag, body: Optional<FeedEmpty>.none)
    }

    func feedCreateChannel(handle: String, title: String, description: String, isPrivate: Bool) async throws -> FeedChannelProfile {
        struct Body: Encodable {
            let handle: String
            let title: String
            let description: String
            let isPrivate: Bool
            enum CodingKeys: String, CodingKey {
                case handle, title, description
                case isPrivate = "private"
            }
        }
        return try await request("POST", "/v1/feed/channels", body: Body(
            handle: handle, title: title, description: description, isPrivate: isPrivate))
    }

    func findChannels(_ query: String) async throws -> [FeedChannel] {
        let term = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let results: FeedSearchResult = try await request("GET", "/v1/feed/search?kind=channels&q=" + term,
                                                         body: Optional<FeedEmpty>.none)
        return results.channels ?? []
    }

    func followChannel(id: String, add: Bool) async throws -> FeedFollowResult {
        try await request(add ? "POST" : "DELETE", "/v1/feed/channels/" + id + "/follow",
                          body: Optional<FeedEmpty>.none)
    }

    func createChannelInvite(id: String) async throws -> String {
        struct Response: Decodable { let code: String }
        let result: Response = try await request("POST", "/v1/feed/channels/" + id + "/invite", body: Optional<FeedEmpty>.none)
        return result.code
    }

    func revokeChannelInvite(id: String) async throws {
        try await requestNoContent("DELETE", "/v1/feed/channels/" + id + "/invite", body: Optional<FeedEmpty>.none)
    }

    func joinChannel(code: String) async throws -> FeedChannelProfile {
        struct Body: Encodable { let code: String }
        return try await request("POST", "/v1/feed/channel-invites/join", body: Body(code: code))
    }

    func myChannels() async throws -> [FeedChannel] {
        try await request("GET", "/v1/feed/my-channels", body: Optional<FeedEmpty>.none)
    }

    func feedChannel(idOrHandle: String) async throws -> FeedChannelProfile {
        try await request("GET", "/v1/feed/channels/" + idOrHandle, body: Optional<FeedEmpty>.none)
    }

    func feedChannelPosts(id: String, before: String?) async throws -> FeedPostList {
        var path = "/v1/feed/channels/" + id + "/posts?limit=20"
        if let before, let encoded = before.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&before=" + encoded
        }
        return try await request("GET", path, body: Optional<FeedEmpty>.none)
    }
}

/// Single local copy, owned until the composer and any in-flight request release it.
final class FeedVideoDraft: Sendable {
    static let maximum = 64 * 1024 * 1024
    let url: URL
    let bytes: Int

    enum Issue: LocalizedError {
        case size, format, unreadable
        var errorDescription: String? {
            switch self {
            case .size: return "Видео должно быть не больше 64 МБ."
            case .format: return "Выберите видео MP4 или MOV."
            case .unreadable: return "Не удалось прочитать видео. Проверьте доступ к файлу."
            }
        }
    }

    /// The caller transfers ownership of a picker-created temporary file, never the original.
    init(temporaryFile file: URL) throws {
        do {
            let count = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard count > 0 else { throw Issue.unreadable }
            guard count <= Self.maximum else { throw Issue.size }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let head = try handle.read(upToCount: 12) ?? Data()
            // Match sniffFeedMedia in the API, including QuickTime from an iPhone.
            guard head.count == 12, String(decoding: head[4..<8], as: UTF8.self) == "ftyp",
                  ["isom", "iso2", "mp41", "mp42", "avc1", "M4V ", "qt  "]
                    .contains(String(decoding: head[8..<12], as: UTF8.self)) else { throw Issue.format }
            url = file
            bytes = count
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    /// Multipart goes to disk so a large video isn't duplicated on the UI heap.
    func multipart(boundary: String) throws -> URL {
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"video.mp4\"\r\nContent-Type: video/mp4\r\n\r\n"
            try Data(header.utf8).write(to: target)
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            try output.seekToEnd()
            let source = try FileHandle(forReadingFrom: url)
            defer { try? source.close() }
            var written = 0
            while let block = try source.read(upToCount: 256 * 1024), !block.isEmpty {
                try Task.checkCancellation()
                written += block.count
                guard written <= bytes else { throw Issue.size }
                try output.write(contentsOf: block)
            }
            guard written == bytes else { throw Issue.unreadable }
            try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
            return target
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }
}
