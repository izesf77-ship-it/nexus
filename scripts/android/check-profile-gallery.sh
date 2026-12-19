#!/usr/bin/env bash
# Exercise the gallery shared by Android and iOS, with a local photo service.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
source_file=Sources/NexusAndroid/ProfileGallery.swift
grep -Fq "$source_file" ios/project.yml
cat > "$work/main.swift" <<'SWIFT'
import Foundation
struct APIUser { let id: String; var avatarURL: String? }
@MainActor final class Photos {
    var ids: [String] = []
    var offline = false
    var writes = 0
    var result: APIUser { APIUser(id: "me", avatarURL: ids.first.map { "/v1/feed/media/" + $0 }) }
    func profilePhotos(userID: String) async throws -> [String] {
        precondition(userID == "me")
        if offline { throw URLError(.notConnectedToInternet) }
        return ids
    }
    func uploadAvatar(data: Data, galleryOwner: String) async throws -> APIUser {
        precondition(galleryOwner == "me")
        writes += 1
        ids.insert(String(data[0]), at: 0)
        return result
    }
    func changeProfilePhoto(id: String, delete: Bool) async throws -> APIUser {
        writes += 1
        ids.removeAll { $0 == id }
        if !delete { ids.insert(id, at: 0) }
        return result
    }
}
@MainActor final class Gallery {
    let user = APIUser(id: "me", avatarURL: "/v1/feed/media/old")
    let api = Photos()
    var update: ((APIUser) -> Void)?
SWIFT
# Replace view state storage with plain properties. Keep the actual request
# handlers, limits, selection and error behaviour of the shared view.
sed -n '/@State private var ids:/,/@State private var revision =/p' "$source_file" |
    sed 's/@State private var/var/' >> "$work/main.swift"
sed -n '/private var current:/,/private var photoURL:/p; /private var canAdd:/p; /@MainActor private func reload()/,$p' "$source_file" |
    sed 's/private //g' >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
@MainActor func verify() async {
    let gallery = Gallery()
    let api = gallery.api
    var primary: String?
    gallery.update = { primary = $0.avatarURL }
    api.offline = true
    await gallery.reload()
    precondition(gallery.current == "old" && !gallery.canAdd && gallery.notice != nil)
    api.offline = false
    await gallery.reload()
    precondition(gallery.canAdd && gallery.remaining == 20 && gallery.notice == nil)
    await gallery.upload(count: 21) { _ in fatalError("must refuse oversized batch") }
    await gallery.upload(count: 20) { Data([UInt8($0)]) }
    precondition(gallery.ids == (0..<20).map(String.init) && primary == gallery.photoURL)
    precondition(gallery.expanded && !gallery.canAdd && !gallery.busy)
    await gallery.upload(count: 1) { _ in fatalError("already full") }
    gallery.selected = 9
    api.ids.swapAt(9, 12)
    await gallery.reload()
    precondition(gallery.selected == 12 && gallery.current == "9")
    await gallery.change("9", delete: false)
    precondition(gallery.selected == 0 && gallery.current == "9" && primary == "/v1/feed/media/9")
    await gallery.change("9", delete: true)
    precondition(gallery.remaining == 1 && gallery.canAdd && primary == "/v1/feed/media/0")
    await gallery.change("unknown", delete: true)
    gallery.update = nil
    await gallery.change("0", delete: true)
    await gallery.upload(count: 1) { _ in fatalError("read-only profile") }
    precondition(api.writes == 22 && !gallery.canAdd)
    gallery.update = { primary = $0.avatarURL }
    api.ids = ["0"]
    gallery.fullscreen = true
    await gallery.reload()
    await gallery.change("0", delete: true)
    precondition(!gallery.expanded && !gallery.fullscreen && primary == nil)
    await gallery.upload(count: 2) { $0 == 0 ? nil : Data([7]) }
    precondition(gallery.ids == ["7"] && gallery.notice?.hasPrefix("Добавлено 1 из 2") == true && !gallery.busy)
    print("PASS: shared profile gallery, offline fallback, 20 photos, order, primary, read-only view, deletion, partial upload")
}
await verify()
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
