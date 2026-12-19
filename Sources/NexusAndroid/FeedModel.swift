//
//  FeedModel.swift
//  NexusAndroid
//
//  Состояние ленты: режим, страницы, оптимистичные реакции, настройки.
//  Логика та же, что в ios/Nexus/Core/FeedStore.swift, но без SwiftUI: на
//  Android объект живёт под @Observable, как Session, а не под
//  ObservableObject. Сеть — общий APIClient из NexusCore, поэтому здесь нет
//  ни одного URL, ни одного JSON-ключа и ни одного запроса, написанного
//  руками.
//

import Foundation
import Observation
import NexusCore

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

@Observable
final class FeedStore {
    private(set) var posts: [FeedPost] = []
    private(set) var loading = false
    private(set) var loadingMore = false
    private(set) var hasMore = false
    private(set) var error: String?
    private(set) var preferences: FeedPreferences?
    private(set) var newPosts = 0
    var needsInterests = false
    var mode: FeedMode = .forYou
    var sort: FeedSort = .latest

    /// Первый запуск уже был. Вкладку пересобирают при каждом переключении,
    /// и без этого флага лента перезагружалась бы каждый раз, когда человек
    /// возвращается из чатов.
    private(set) var bootstrapped = false

    /// Свой id нужен карточке, чтобы показать «Удалить» и «Закрепить»
    /// только у собственных публикаций.
    var myID: String?

    private var api: APIClient?
    private var cursor: String?
    private var pending: [FeedPost] = []
    private var seen = Set<String>()

    init() {}

    func attach(_ client: APIClient) {
        api = client
    }

    // MARK: - Загрузка

    func bootstrap() async {
        guard let api, !bootstrapped else { return }
        bootstrapped = true
        do {
            let prefs = try await api.feedPreferences()
            preferences = prefs
            let seenBefore = UserDefaults.standard.bool(forKey: "feed.interestsSeen")
            needsInterests = prefs.interests.isEmpty && !seenBefore
        } catch {
            // Пустая строка настроек — не ошибка, о которой человеку есть
            // что делать: лента просто останется общей.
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

    /// Тихое обновление первой страницы: список под пальцем не дёргается,
    /// появляется только пилюля «Показать N новых».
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
            // Опрос — необязательная вещь: его сбой не должен трогать ленту.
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
        // Channels are temporarily hidden from NEXUS Feed. Filter channel
        // posts at the source so no channel author/avatar leaks into the UI.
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

    // MARK: - Реакции

    /// Позиция ищется по id, а не запоминается числом: между тапом и ответом
    /// сервера список мог перезагрузиться, и старый индекс указывает уже в
    /// другое место — или за конец массива.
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

    // MARK: - Публикация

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

    // MARK: - Люди и настройки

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
            return try await api.feedBookmarks().posts
        } catch {
            self.error = message(error)
            return []
        }
    }

    // MARK: - Публикация целиком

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

    // MARK: - Ошибки

    private func message(_ error: Error) -> String {
        if let apiError = error as? APIError {
            return apiError.detail ?? apiError.code
        }
        return "Не удалось загрузить ленту"
    }
}

// MARK: - Время и счётчики

enum FeedTime {
    static func short(_ raw: String) -> String {
        // Go отдаёт RFC3339Nano, поэтому парсер общий с сообщениями:
        // ISO8601DateFormatter по умолчанию на шести знаках дроби сдаётся,
        // и подпись молча осталась бы пустой.
        guard let date = DateParsing.date(from: raw) else { return "" }
        let seconds = max(0, Date().timeIntervalSince(date))
        if seconds < 60 { return "сейчас" }
        if seconds < 3600 { return "\(Int(seconds / 60))м" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))ч" }
        if seconds < 604_800 { return "\(Int(seconds / 86_400))д" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM"
        return formatter.string(from: date)
    }
}

enum FeedCount {
    static func short(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
        return "\(value)"
    }
}

// MARK: - Медиа

enum FeedMediaURL {
    static func url(_ path: String) -> URL? {
        guard let base = URL(string: NexusConfig.apiURL.absoluteString) else { return nil }
        return URL(string: path, relativeTo: base)?.absoluteURL
    }
}
