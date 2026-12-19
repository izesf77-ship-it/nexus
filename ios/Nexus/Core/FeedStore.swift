//
//  FeedStore.swift
//  NEXUS
//
//  One owner for the feed's state: which tab is open, the pages already
//  loaded, optimistic reactions and the preferences screen. Views stay dumb.
//

import Foundation
import SwiftUI

enum FeedMode: String, CaseIterable, Identifiable {
    case forYou
    case following

    var id: String { rawValue }
    var title: String {
        switch self {
        case .forYou: return "Для Вас"
        case .following: return "Добавлены"
        }
    }
}

enum FeedSort: String, CaseIterable, Identifiable {
    case latest
    case top

    var id: String { rawValue }
    var title: String {
        switch self {
        case .latest: return "Сначала новые"
        case .top: return "Важное"
        }
    }
}

@MainActor
final class FeedStore: ObservableObject {
    @Published private(set) var posts: [FeedPost] = []
    @Published private(set) var loading = false
    @Published private(set) var loadingMore = false
    @Published private(set) var hasMore = false
    @Published private(set) var error: String?
    @Published private(set) var preferences: FeedPreferences?
    @Published private(set) var newPosts = 0
    @Published private(set) var unreadNotifications = 0
    @Published var needsInterests = false
    @Published var mode: FeedMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "feed.mode")
        }
    }
    @Published var sort: FeedSort = .latest

    private var api: APIClient?
    private var cursor: String?
    private var pending: [FeedPost] = []
    private var seen = Set<String>()

    var myID: String?

    init() {
        mode = FeedMode(rawValue: UserDefaults.standard.string(forKey: "feed.mode") ?? "") ?? .forYou
    }

    func attach(_ api: APIClient) {
        self.api = api
    }

    // MARK: - Loading

    func bootstrap() async {
        guard let api else { return }
        do {
            let prefs = try await api.feedPreferences()
            preferences = prefs
            let seenBefore = UserDefaults.standard.bool(forKey: "feed.interestsSeen")
            needsInterests = prefs.interests.isEmpty && !seenBefore
        } catch {
            // A missing preferences row is not an error the person can act on.
        }
        await reload()
    }

    func reload() async {
        guard let api, !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let page = mode == .forYou
                ? try await api.feedForYou(cursor: nil)
                : try await api.feedFollowing(sort: sort.rawValue, cursor: nil)
            apply(page: page, replace: true)
        } catch {
            self.error = message(error)
        }
    }

    func loadMore() async {
        guard let api, !loading, !loadingMore, hasMore, let cursor else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let page = mode == .forYou
                ? try await api.feedForYou(cursor: cursor)
                : try await api.feedFollowing(sort: sort.rawValue, cursor: cursor)
            apply(page: page, replace: false)
        } catch {
            self.error = message(error)
        }
    }

    /// Polls the first page without touching what is on screen. A pill appears
    /// instead of the list jumping under the reader's thumb.
    func checkForNew() async {
        guard let api, !loading, !posts.isEmpty else { return }
        do {
            let page = mode == .forYou
                ? try await api.feedForYou(cursor: nil)
                : try await api.feedFollowing(sort: sort.rawValue, cursor: nil)
            let known = Set(posts.map(\.id))
            let fresh = page.posts.filter { $0.channel == nil && !known.contains($0.id) }
            pending = fresh
            newPosts = fresh.count
        } catch {
            // Polling is best-effort; a failure must not disturb the feed.
        }
    }

    func showNewPosts() async {
        guard !pending.isEmpty else { return }
        posts = pending + posts
        pending = []
        newPosts = 0
        await reload()
    }

    private func apply(page: FeedPage, replace: Bool) {
        // Channels are temporarily hidden from NEXUS Feed; their posts must
        // not leak into the main/following feed.
        var incoming = page.posts.filter { $0.channel == nil }
        if replace {
            seen = Set(incoming.map(\.id))
            posts = incoming
        } else {
            incoming = incoming.filter { !seen.contains($0.id) }
            seen.formUnion(incoming.map(\.id))
            posts.append(contentsOf: incoming)
        }
        cursor = page.nextCursor
        hasMore = page.hasMore
        newPosts = 0
        pending = []
    }

    // MARK: - Reactions

    /// Индекс по id, а не сохранённый Int: между тапом и ответом сервера
    /// список мог перезагрузиться, и старый индекс уже указывает в другое
    /// место (или за конец массива).
    private func position(of id: String) -> Int? {
        posts.firstIndex { $0.id == id }
    }

    func toggleLike(_ post: FeedPost) async {
        guard let api, let index = position(of: post.id) else { return }
        let before = posts[index]
        posts[index].liked.toggle()
        posts[index].likeCount = max(0, posts[index].likeCount + (posts[index].liked ? 1 : -1))
        do {
            let result = try await api.feedLike(id: post.id, add: posts[index].liked)
            guard let current = position(of: before.id) else { return }
            if let liked = result.liked { posts[current].liked = liked }
            if let count = result.likeCount { posts[current].likeCount = count }
        } catch {
            if let current = position(of: before.id) {
                posts[current].liked = before.liked
                posts[current].likeCount = before.likeCount
            }
            self.error = message(error)
        }
    }

    func toggleBookmark(_ post: FeedPost) async {
        guard let api, let index = position(of: post.id) else { return }
        let before = posts[index]
        posts[index].bookmarked.toggle()
        posts[index].bookmarkCount = max(0, posts[index].bookmarkCount + (posts[index].bookmarked ? 1 : -1))
        do {
            let result = try await api.feedBookmark(id: post.id, add: posts[index].bookmarked)
            guard let current = position(of: before.id) else { return }
            if let value = result.bookmarked { posts[current].bookmarked = value }
            if let count = result.bookmarkCount { posts[current].bookmarkCount = count }
        } catch {
            if let current = position(of: before.id) {
                posts[current].bookmarked = before.bookmarked
                posts[current].bookmarkCount = before.bookmarkCount
            }
            self.error = message(error)
        }
    }

    func toggleRepost(_ post: FeedPost) async {
        guard let api, let index = position(of: post.id) else { return }
        let before = posts[index]
        posts[index].reposted.toggle()
        posts[index].repostCount = max(0, posts[index].repostCount + (posts[index].reposted ? 1 : -1))
        do {
            let result = try await api.feedRepost(id: post.id, add: posts[index].reposted)
            guard let current = position(of: before.id) else { return }
            if let value = result.reposted { posts[current].reposted = value }
            if let count = result.repostCount { posts[current].repostCount = count }
            if posts[current].reposted { await reload() }
        } catch {
            if let current = position(of: before.id) {
                posts[current].reposted = before.reposted
                posts[current].repostCount = before.repostCount
            }
            self.error = message(error)
        }
    }

    // MARK: - Publishing

    func create(text: String, images: [Data], video: FeedVideoDraft? = nil) async -> Bool {
        guard let api else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty || video != nil else { return false }
        guard video == nil || images.isEmpty else {
            self.error = "К публикации можно добавить одно видео или до четырёх фото."
            return false
        }
        do {
            var mediaIDs: [String] = []
            if let video {
                let uploaded = try await api.uploadFeedVideo(video)
                mediaIDs.append(uploaded.id)
            }
            for (index, data) in images.prefix(4).enumerated() {
                let upload = try await api.uploadFeedMedia(data: data, filename: "photo-\(index).jpg")
                mediaIDs.append(upload.id)
            }
            let post = try await api.feedCreatePost(
                text: trimmed, mediaIDs: mediaIDs, replyTo: nil, quoteOf: nil,
                channelID: nil, topics: [], clientID: UUID().uuidString.lowercased())
            posts.insert(post, at: 0)
            seen.insert(post.id)
            UserDefaults.standard.removeObject(forKey: "feed.draft")
            return true
        } catch {
            self.error = message(error)
            return false
        }
    }

    func delete(_ post: FeedPost) async {
        guard let api else { return }
        do {
            try await api.feedDeletePost(id: post.id)
            posts.removeAll { $0.id == post.id }
        } catch {
            self.error = message(error)
        }
    }

    func pin(_ post: FeedPost) async {
        guard let api else { return }
        do {
            try await api.feedPin(id: post.id, on: !post.pinned)
            await reload()
        } catch {
            self.error = message(error)
        }
    }

    // MARK: - People and preferences

    func follow(userID: String, add: Bool) async -> Bool {
        guard let api else { return false }
        do {
            _ = try await api.feedFollow(userID: userID, add: add)
            return true
        } catch {
            self.error = message(error)
            return false
        }
    }

    func saveInterests(_ interests: [String]) async {
        guard let api else { return }
        do {
            let prefs = try await api.feedPutPreferences(
                interests: interests,
                recommendations: preferences?.recommendations ?? true,
                autoplay: preferences?.autoplay ?? "wifi")
            preferences = prefs
            needsInterests = false
            UserDefaults.standard.set(true, forKey: "feed.interestsSeen")
            await reload()
        } catch {
            self.error = message(error)
        }
    }

    func setRecommendations(_ enabled: Bool) async {
        guard let api else { return }
        do {
            let prefs = try await api.feedPutPreferences(
                interests: preferences?.interests ?? [],
                recommendations: enabled,
                autoplay: preferences?.autoplay ?? "wifi")
            preferences = prefs
            await reload()
        } catch {
            self.error = message(error)
        }
    }

    func muteAuthor(_ post: FeedPost) async {
        guard let api else { return }
        do {
            try await api.feedFeedback(targetType: "author", targetID: post.author.id, kind: "mute")
            posts.removeAll { $0.author.id == post.author.id }
        } catch {
            self.error = message(error)
        }
    }

    func notInterested(_ post: FeedPost) async {
        guard let api else { return }
        do {
            try await api.feedFeedback(targetType: "post", targetID: post.id, kind: "not_interested")
            posts.removeAll { $0.id == post.id }
        } catch {
            self.error = message(error)
        }
    }

    func report(_ post: FeedPost) async {
        guard let api else { return }
        do {
            try await api.feedFeedback(targetType: "post", targetID: post.id, kind: "report")
        } catch {
            self.error = message(error)
        }
    }

    func bookmarks() async -> [FeedPost] {
        guard let api else { return [] }
        do {
            return try await api.feedBookmarks().posts.filter { $0.channel == nil }
        } catch {
            self.error = message(error)
            return []
        }
    }

    // MARK: - Detail

    func loadPost(id: String) async -> FeedPost? {
        guard let api else { return nil }
        do {
            return try await api.feedPost(id: id)
        } catch {
            self.error = message(error)
            return nil
        }
    }

    func loadComments(id: String, before: String?) async -> FeedCommentPage? {
        guard let api else { return nil }
        do {
            return try await api.feedComments(id: id, before: before)
        } catch {
            self.error = message(error)
            return nil
        }
    }

    func reply(to post: FeedPost, text: String) async -> FeedPost? {
        guard let api else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            let comment = try await api.feedCreateComment(
                postID: post.id, text: trimmed, clientID: UUID().uuidString.lowercased())
            if let index = posts.firstIndex(where: { $0.id == post.id }) {
                posts[index].replyCount += 1
            }
            return comment
        } catch {
            self.error = message(error)
            return nil
        }
    }

    // MARK: - Errors

    private func message(_ error: Error) -> String {
        if let apiError = error as? APIError {
            return apiError.detail ?? apiError.code
        }
        return "Не удалось загрузить ленту"
    }
}
