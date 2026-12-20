#!/usr/bin/env bash
# Exercise the client and the shared theme model with an in-memory API.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat ios/Nexus/Core/ThemeSupport.swift ios/Nexus/Design/ThemeModel.swift > "$work/main.swift"
sed -n '/^struct AppearancePayload:/,/^}/p; /^struct APIAppearance:/,/^}/p' ios/Nexus/Core/API.swift >> "$work/main.swift"
sed '/^import NexusCore/d; /^import Observation/d; /^@Observable/d' Sources/NexusAndroid/AndroidAppearance.swift >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
@MainActor final class APIClient {
    var offline = false
    var writes: [AppearancePayload] = []
    var duringGet: (() async -> Void)?
    func appearance() async throws -> APIAppearance {
        let stale = writes.last
        await duringGet?()
        return APIAppearance(appearance: stale)
    }
    func putAppearance(_ payload: AppearancePayload) async throws {
        if offline { throw URLError(.notConnectedToInternet) }
        writes.append(payload)
    }
}
@MainActor func verify() async throws {
    let owner = UUID().uuidString
    defer { UserDefaults.standard.removeObject(forKey: "nexus.appearance.v1." + owner) }
    let api = APIClient()
    let prefs = AndroidAppearance(owner: owner)
    let theme = NXThemeCatalog.builtIn[1]
    try await prefs.apply(theme, api: api)
    let presets = NXChatBackgroundPreset.all.filter { $0.id != theme.wallpaper }
    let first = presets[0].id
    let second = presets[1].id
    api.duringGet = { await prefs.setDefaultBackground(first, api: api) }
    await prefs.synchronize(api)
    precondition(prefs.active == theme && prefs.wallpaper == first && prefs.custom.isEmpty)
    precondition(api.writes.last?.defaultBackground == first && api.writes.last?.themeID == theme.id)
    api.duringGet = nil
    api.offline = true
    await prefs.setDefaultBackground(second, api: api)
    precondition(prefs.pending && prefs.problem != nil)
    let reloaded = AndroidAppearance(owner: owner)
    precondition(reloaded.pending && reloaded.wallpaper == second)
    api.offline = false
    await reloaded.synchronize(api)
    precondition(!reloaded.pending && api.writes.last?.defaultBackground == second)
    let count = api.writes.count
    await reloaded.setDefaultBackground("unknown-id", api: api)
    reloaded.stop()
    await reloaded.setDefaultBackground(first, api: api)
    precondition(api.writes.count == count && reloaded.wallpaper == second)
    let custom = prefs.newDraft()
    try custom.validate()
    precondition(custom.id != theme.id && custom.name == "Моя тема" && custom.summary.isEmpty)
    precondition(custom.wallpaper == theme.wallpaper && prefs.active == theme && prefs.custom.isEmpty)
    try await prefs.apply(custom, api: api)
    precondition(prefs.custom == [custom] && prefs.active == custom)
    let another = prefs.newDraft()
    precondition(another.id != custom.id && prefs.active == custom && prefs.custom == [custom])
    try await prefs.apply(.nexus, api: api)
    let restored = AndroidAppearance(owner: owner)
    precondition(restored.active == .nexus && restored.wallpaper == NXTheme.nexus.wallpaper)
    precondition(restored.custom == [custom] && api.writes.last?.themeID == NXTheme.nexus.id)
    try await prefs.apply(custom, api: api)
    print("PASS: new theme drafts are independent, reset preserves custom themes across restart")
    await prefs.deleteCustom(id: NXTheme.nexus.id, api: api)
    precondition(prefs.active == custom)
    await prefs.deleteCustom(id: custom.id, api: api)
    precondition(prefs.custom.isEmpty && prefs.active == NXTheme.nexus)
    precondition(api.writes.last?.themeID == NXTheme.nexus.id)
    try await prefs.apply(custom, api: api)
    try await prefs.apply(theme, api: api)
    let beforeDeletion = api.writes.count
    await prefs.deleteCustom(id: custom.id, api: api)
    precondition(prefs.custom.isEmpty && prefs.active == theme && api.writes.count == beforeDeletion)
    print("PASS: protected built-ins, active theme fallback, inactive theme deletion")
    print("PASS: stale GET, theme preservation, offline restart, retry, invalid preset, logout")
}
try await verify()
SWIFT
"${SWIFT_FRONTEND:-swift-frontend}" -interpret "$work/main.swift"
