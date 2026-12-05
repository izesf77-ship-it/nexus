//
//  FeedTests.swift
//  NexusTests
//
//  Wire-format tests for NEXUS FEED. These lock the contract with
//  internal/mvp/feed*.go: snake_case keys, counters as integers, timestamps as
//  RFC3339Nano. A decoder that quietly drops a field shows up here instead of
//  in a screenshot with a missing timestamp.
//

import XCTest
@testable import Nexus

final class FeedTests: XCTestCase {

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        let data = Data(json.utf8)
        return try JSONDecoder().decode(type, from: data)
    }

    // MARK: - Posts

    /// Полный ответ сервера: канал, медиа, темы, цитата, причина ранжирования.
    func testPostDecodesFullServerPayload() throws {
        let json = """
        {
          "id": "01J8Z3Q4X0000000000000000A",
          "kind": "post",
          "body": "Первый пост #nexus",
          "author": {"id": "u-alice", "username": "alice", "display_name": "Alice", "verified": true},
          "channel": {"id": "c-1", "handle": "nexus", "title": "NEXUS", "description": "новости",
                      "verified": true, "private": false},
          "media": [{"id": "m-1", "kind": "image", "url": "/v1/feed/media/m-1",
                     "width": 1600, "height": 900, "alt": "скриншот"}],
          "topics": ["tech"],
          "link_url": "https://example.com/a",
          "created_at": "2026-12-02T05:46:43.102299+08:00",
          "edited_at": "2026-12-02T06:00:00Z",
          "like_count": 12,
          "reply_count": 3,
          "repost_count": 2,
          "bookmark_count": 1,
          "liked": true,
          "bookmarked": false,
          "reposted": false,
          "pinned": true,
          "reply_to": "p-parent",
          "root_id": "p-root",
          "depth": 2,
          "repost_of": {
            "id": "p-quoted", "body": "цитата",
            "author": {"id": "u-bob", "username": "bob", "display_name": "Bob", "verified": false},
            "media": [], "created_at": "2026-12-01T10:00:00Z"
          },
          "reason": "вы подписаны"
        }
        """

        let post = try decode(FeedPost.self, json)
        XCTAssertEqual(post.id, "01J8Z3Q4X0000000000000000A")
        XCTAssertEqual(post.kind, "post")
        XCTAssertEqual(post.author.displayName, "Alice")
        XCTAssertTrue(post.author.verified)
        XCTAssertEqual(post.author.handle, "@alice")
        XCTAssertEqual(post.channel?.handle, "nexus")
        XCTAssertEqual(post.channel?.isPrivate, false)
        XCTAssertEqual(post.media.count, 1)
        XCTAssertEqual(post.media.first?.width, 1600)
        XCTAssertEqual(post.media.first?.alt, "скриншот")
        XCTAssertEqual(post.topicList, ["tech"])
        XCTAssertEqual(post.linkURL, "https://example.com/a")
        XCTAssertEqual(post.likeCount, 12)
        XCTAssertEqual(post.replyCount, 3)
        XCTAssertEqual(post.repostCount, 2)
        XCTAssertEqual(post.bookmarkCount, 1)
        XCTAssertTrue(post.liked)
        XCTAssertFalse(post.bookmarked)
        XCTAssertTrue(post.pinned)
        XCTAssertEqual(post.replyTo, "p-parent")
        XCTAssertEqual(post.rootID, "p-root")
        XCTAssertEqual(post.depth, 2)
        XCTAssertEqual(post.repostOf?.id, "p-quoted")
        XCTAssertEqual(post.repostOf?.author.username, "bob")
        XCTAssertEqual(post.reason, "вы подписаны")
    }

    /// Пост без медиа, тем, цитаты и причины. Сервер всегда присылает
    /// `"media": []`, остальные необязательные поля просто отсутствуют —
    /// декодер не должен на этом падать.
    func testPostDecodesMinimalPayload() throws {
        let json = """
        {
          "id": "p-1", "kind": "reply", "body": "ок",
          "author": {"id": "u-1", "username": "", "display_name": "Без имени", "verified": false},
          "media": [], "created_at": "2026-12-02T05:46:43Z",
          "like_count": 0, "reply_count": 0, "repost_count": 0, "bookmark_count": 0,
          "liked": false, "bookmarked": false, "reposted": false, "pinned": false,
          "depth": 0
        }
        """
        let post = try decode(FeedPost.self, json)
        XCTAssertTrue(post.media.isEmpty)
        XCTAssertNil(post.channel)
        XCTAssertNil(post.repostOf)
        XCTAssertNil(post.reason)
        XCTAssertNil(post.editedAt)
        XCTAssertEqual(post.topicList, [])
        XCTAssertEqual(post.author.handle, "", "пустой username не должен превращаться в «@»")
    }

    func testPageDecodesCursorAndFlags() throws {
        let json = """
        {"posts": [], "next_cursor": "djE6MjA6MTc2NDY2NjQwMzEwMjI5OTAwMA==",
         "has_more": true, "mode": "for-you", "sort": "latest"}
        """
        let page = try decode(FeedPage.self, json)
        XCTAssertTrue(page.posts.isEmpty)
        XCTAssertEqual(page.nextCursor, "djE6MjA6MTc2NDY2NjQwMzEwMjI5OTAwMA==")
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.mode, "for-you")
    }

    /// `next_cursor` приходит с omitempty: последняя страница приходит без него.
    func testPageWithoutCursor() throws {
        let page = try decode(FeedPage.self, "{\"posts\": [], \"has_more\": false}")
        XCTAssertNil(page.nextCursor)
        XCTAssertFalse(page.hasMore)
    }

    // MARK: - Media

    func testMediaAspectRatio() throws {
        let wide = try decode(FeedMedia.self,
                              #"{"id":"m","kind":"image","url":"/x","width":1600,"height":900}"#)
        XCTAssertEqual(wide.aspectRatio, CGFloat(16.0 / 9.0), accuracy: 0.001)
        XCTAssertFalse(wide.isVideo)

        let video = try decode(FeedMedia.self,
                               #"{"id":"v","kind":"video","url":"/y","duration_ms":12000}"#)
        XCTAssertTrue(video.isVideo)
        XCTAssertEqual(video.durationMS, 12000)
        XCTAssertEqual(video.aspectRatio, CGFloat(16.0 / 9.0), accuracy: 0.001,
                       "без размеров остаётся безопасное соотношение")

        let broken = try decode(FeedMedia.self,
                                #"{"id":"b","kind":"image","url":"/z","width":0,"height":0}"#)
        XCTAssertEqual(broken.aspectRatio, CGFloat(16.0 / 9.0), accuracy: 0.001)
    }

    /// Бейдж длительности на постере видео. Без длительности бейджа нет,
    /// а не «0:00».
    func testVideoDurationLabel() throws {
        let short = try decode(FeedMedia.self,
                               #"{"id":"v1","kind":"video","url":"/v","duration_ms":12000}"#)
        XCTAssertEqual(short.durationLabel, "0:12")

        let long = try decode(FeedMedia.self,
                              #"{"id":"v2","kind":"video","url":"/v","duration_ms":125000}"#)
        XCTAssertEqual(long.durationLabel, "2:05")

        let unknown = try decode(FeedMedia.self,
                                 #"{"id":"v3","kind":"video","url":"/v","duration_ms":0}"#)
        XCTAssertNil(unknown.durationLabel)

        let image = try decode(FeedMedia.self, #"{"id":"i","kind":"image","url":"/i"}"#)
        XCTAssertNil(image.durationLabel)
        XCTAssertFalse(image.isVideo)
    }

    // MARK: - Time and counters

    /// Go отдаёт время как RFC3339Nano. Именно на шести знаках дроби
    /// ISO8601DateFormatter по умолчанию сдаётся, и подпись поста исчезала.
    func testTimeLabelParsesNanoseconds() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let twoHoursAgo = Date().addingTimeInterval(-2 * 3600 - 30)
        let raw = formatter.string(from: twoHoursAgo).replacingOccurrences(of: "Z", with: "299Z")
        XCTAssertTrue(raw.contains("."), "фикстура должна содержать дробную часть")
        XCTAssertEqual(FeedTime.short(raw), "2ч")
    }

    func testTimeLabelBuckets() {
        func label(secondsAgo: TimeInterval) -> String {
            let date = Date().addingTimeInterval(-secondsAgo)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return FeedTime.short(formatter.string(from: date))
        }
        XCTAssertEqual(label(secondsAgo: 5), "сейчас")
        XCTAssertEqual(label(secondsAgo: 5 * 60), "5м")
        XCTAssertEqual(label(secondsAgo: 3 * 3600), "3ч")
        XCTAssertEqual(label(secondsAgo: 3 * 86_400), "3д")
        XCTAssertEqual(FeedTime.short("не дата"), "")
    }

    func testCountShort() {
        XCTAssertEqual(FeedCount.short(0), "0")
        XCTAssertEqual(FeedCount.short(999), "999")
        XCTAssertEqual(FeedCount.short(1_500), "1.5K")
        XCTAssertEqual(FeedCount.short(1_200_000), "1.2M")
    }

    // MARK: - Preferences, reactions, profile

    func testPreferencesDecode() throws {
        let json = """
        {"interests": ["tech", "design"], "languages": ["ru"],
         "recommendations": false, "autoplay": "never"}
        """
        let prefs = try decode(FeedPreferences.self, json)
        XCTAssertEqual(prefs.interests, ["tech", "design"])
        XCTAssertEqual(prefs.languages, ["ru"])
        XCTAssertFalse(prefs.recommendations)
        XCTAssertEqual(prefs.autoplay, "never")
    }

    /// Ответ на лайк приходит частичным: у закладки своих полей нет.
    func testReactionResultIsPartial() throws {
        let result = try decode(FeedReactionResult.self,
                                #"{"liked": true, "like_count": 4, "changed": true}"#)
        XCTAssertEqual(result.liked, true)
        XCTAssertEqual(result.likeCount, 4)
        XCTAssertEqual(result.changed, true)
        XCTAssertNil(result.bookmarked)
        XCTAssertNil(result.repostCount)
    }

    func testProfileDecodesServerFlags() throws {
        let json = """
        {"id": "u-1", "username": "alice", "display_name": "Alice", "bio": "привет",
         "verified": false, "followers": 3, "following": 4, "posts": 5,
         "is_following": true, "is_me": false, "banner_url": "/v1/feed/media/b"}
        """
        let profile = try decode(FeedProfile.self, json)
        XCTAssertTrue(profile.isFollowing)
        XCTAssertFalse(profile.isMe)
        XCTAssertEqual(profile.bannerURL, "/v1/feed/media/b")
        XCTAssertNil(profile.pinned)
    }

    // MARK: - Client-side enums that outlive a release

    /// Эти строки лежат в UserDefaults и уходят на сервер как `sort`.
    /// Переименование молча сбросило бы выбранную вкладку у всех.
    func testStoredRawValuesAreStable() {
        XCTAssertEqual(FeedMode.forYou.rawValue, "forYou")
        XCTAssertEqual(FeedMode.following.rawValue, "following")
        XCTAssertEqual(FeedSort.latest.rawValue, "latest")
        XCTAssertEqual(FeedSort.top.rawValue, "top")
        XCTAssertEqual(FeedMode.allCases.count, 2)
        XCTAssertEqual(FeedMode.forYou.title, "Для Вас")
        XCTAssertEqual(FeedMode.following.title, "Добавлены")
    }
}
