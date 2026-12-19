#!/usr/bin/env bash
# Host checks for Android state handling with iOS wire types and an offline feed stub.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
{
echo 'import Foundation'
sed -n '/^enum DateParsing {/,/^}/p; /^struct NXPresence:/,/^}/p; /^struct NXTyping:/,/^}/p' ios/Nexus/Core/Models.swift
sed -n '/^struct PresenceFrame:/,/^}/p' ios/Nexus/Core/Realtime.swift
cat <<'SWIFT'
final class PresenceClient {
    init(api: APIClient) {}
    func start(onPresence: @escaping (PresenceFrame) async -> Void,
               onTyping: @escaping (PresenceFrame) async -> Void,
               onConnectionChange: @escaping (Bool) -> Void) {}
    func stop() {}
    func sendTyping(chatID: String, kind: String) {}
    func stopTyping(chatID: String) {}
}
SWIFT
sed '/^import /d; /^@Observable/d' Sources/NexusAndroid/AndroidPresence.swift
cat <<'SWIFT'
struct Post { let id: String }
struct FeedVideoDraft {}
struct TestFailure: Error {}
final class APIClient {
    var uploaded: [String] = []
    var published: [[String]] = []
    var fail = false
    func uploadFeedVideo(_ video: FeedVideoDraft) async throws -> Post {
        if fail { throw TestFailure() }
        uploaded.append("clip")
        return Post(id: "clip")
    }
    func uploadFeedMedia(data: Data, filename: String) async throws -> Post {
        if fail { throw TestFailure() }
        uploaded.append(filename)
        return Post(id: filename)
    }
    func feedCreatePost(text: String, mediaIDs: [String], replyTo: String?, quoteOf: String?,
                        channelID: String?, topics: [String], clientID: String) async throws -> Post {
        published.append(mediaIDs)
        return Post(id: clientID)
    }
}
final class TestFeed {
    var api: APIClient? = APIClient()
    var posts: [Post] = []
    var seen = Set<String>()
    var error: String?
    func message(_ error: Error) -> String { "failure" }
SWIFT
sed -n '/    func create(text: String, images:/,/^    }/p' Sources/NexusAndroid/FeedModel.swift
cat <<'SWIFT'
}
let state = AndroidPresence()
func event(_ id: String, _ kind: String) throws {
    let json = #"{"type":"typing","chat_id":"chat","user_id":"\#(id)","kind":"\#(kind)"}"#
    state.receive(try JSONDecoder().decode(PresenceFrame.self, from: Data(json.utf8)), owner: "me")
}
try event("me", "text")
precondition(state.typing.isEmpty)
try event("alice", "text")
precondition(state.typing["chat"]?.label == "печатает…")
try event("bob", "voice")
try event("alice", "none")
precondition(state.typing["chat"]?.voice == true)
try event("bob", "none")
precondition(state.typing.isEmpty)
try event("alice", "upload")
precondition(state.typing["chat"]?.label == "отправляет фото…")
state.expire(now: Date.distantFuture)
precondition(state.typing.isEmpty)
print("PASS: self suppression, group typing, voice, explicit stop, photo, expiry")
let feed = TestFeed()
let api = feed.api!
let empty = await feed.create(text: "  ", images: [])
precondition(!empty && api.published.isEmpty)
let photos = Array(repeating: Data([1]), count: 5)
let accepted = await feed.create(text: "", images: photos)
precondition(accepted && api.published == [["photo-0.jpg", "photo-1.jpg", "photo-2.jpg", "photo-3.jpg"]])
api.fail = true
let failed = await feed.create(text: "Hello", images: photos)
precondition(!failed && api.published.count == 1 && feed.posts.count == 1)
let plain = await feed.create(text: "Hello", images: [])
precondition(plain && feed.posts.count == 2 && api.published.last?.isEmpty == true)
let clip = FeedVideoDraft()
let failVideo = await feed.create(text:"Не публиковать без видео",images:[],video:clip)
precondition(!failVideo && api.published.count == 2)
api.fail = false
let mixed = await feed.create(text:"",images:photos,video:clip)
precondition(!mixed && api.published.count == 2 && api.uploaded.count == 4)
let videoOnly = await feed.create(text:"",images:[],video:clip)
let withText = await feed.create(text:"Тест",images:[],video:clip)
precondition(videoOnly && withText && api.published.suffix(2) == [["clip"], ["clip"]])
print("PASS: text, four-photo limit, order, video-only, video with text, mixed media refused, upload errors")
SWIFT
} > "$work/main.swift"
for store in Sources/NexusAndroid/FeedModel.swift ios/Nexus/Core/FeedStore.swift; do
    sed -n '/    func create(text: String, images:/,/^    }/p' "$store" > "$work/actual"
    sed -n '/    func create(text: String, images:/,/^    }/p' "$work/main.swift" > "$work/reference"
    diff -u "$work/reference" "$work/actual"
done
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
