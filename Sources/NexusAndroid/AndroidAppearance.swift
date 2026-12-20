import Foundation
import Observation
import NexusCore

/// Per-account local state. A pending local choice takes precedence over a stale GET.
@Observable
final class AndroidAppearance {
    private struct Saved: Codable {
        var selected = NXTheme.nexus.id
        var custom: [NXTheme] = []
        var wallpaper = NXTheme.nexus.wallpaper
        var pending = false
    }

    private let key: String
    private var state = Saved()
    private var revision = 0
    private(set) var syncing = false
    private(set) var problem: String?
    private var stopped = false

    init(owner: String? = nil) {
        key = "nexus.appearance.v1." + (owner ?? "guest")
        guard owner != nil, let bytes = UserDefaults.standard.data(forKey: key),
              var stored = try? JSONDecoder().decode(Saved.self, from: bytes) else { return }
        stored.custom = stored.custom.filter { !NXThemeCatalog.isBuiltIn($0.id) && (try? $0.validate()) != nil }
        if NXChatBackgroundPreset.preset(id: stored.wallpaper) == nil { stored.wallpaper = "nexus" }
        state = stored
    }

    var active: NXTheme {
        NXThemeCatalog.theme(id: state.selected) ?? state.custom.first { $0.id == state.selected } ?? .nexus
    }
    var wallpaper: String { state.wallpaper }
    var custom: [NXTheme] { state.custom }
    var pending: Bool { state.pending }

    /// "Создать тему" never edits the current theme, including custom ones.
    func newDraft() -> NXTheme {
        var copy = active
        copy.id = UUID().uuidString.lowercased()
        copy.name = "Моя тема"
        copy.author = "Вы"
        copy.summary = ""
        return copy
    }

    private func persist() {
        if let bytes = try? JSONEncoder().encode(state) { UserDefaults.standard.set(bytes, forKey: key) }
    }

    func stop() { stopped = true }

    private func select(_ theme: NXTheme, background: String) {
        if !NXThemeCatalog.isBuiltIn(theme.id) {
            state.custom.removeAll { $0.id == theme.id }
            state.custom.insert(theme, at: 0)
        }
        state.selected = theme.id
        state.wallpaper = NXChatBackgroundPreset.preset(id: background)?.id ?? theme.wallpaper
    }

    @MainActor func apply(_ theme: NXTheme, api: APIClient) async throws {
        guard !stopped else { throw CancellationError() }
        try theme.validate()
        revision += 1
        select(theme, background: theme.wallpaper)
        state.pending = true
        persist()
        await synchronize(api)
    }

    @MainActor func deleteCustom(id: String, api: APIClient) async {
        guard !stopped, !NXThemeCatalog.isBuiltIn(id), state.custom.contains(where: { $0.id == id }) else { return }
        let wasActive = state.selected == id
        state.custom.removeAll { $0.id == id }
        if wasActive {
            revision += 1
            select(.nexus, background: NXTheme.nexus.wallpaper)
            state.pending = true
        }
        persist()
        if wasActive { await synchronize(api) }
    }

    // Wallpaper is an independent server preference, not a custom theme.
    @MainActor func setDefaultBackground(_ id: String, api: APIClient) async {
        guard !stopped, NXChatBackgroundPreset.preset(id: id) != nil else { return }
        revision += 1
        state.wallpaper = id
        state.pending = true
        persist()
        await synchronize(api)
    }

    @MainActor func synchronize(_ api: APIClient) async {
        guard !syncing, !stopped else { return }
        syncing = true
        defer { syncing = false }
        problem = nil
        if !state.pending {
            let start = revision
            do {
                let remote = try await api.appearance()
                if !stopped, start == revision, let payload = remote.appearance {
                    let theme = NXThemeCatalog.theme(id: payload.themeID) ?? payload.customTheme
                    guard let theme, theme.id == payload.themeID else { throw NXThemeError.unreadable }
                    try theme.validate()
                    select(theme, background: payload.defaultBackground)
                    persist()
                }
            } catch {
                if start == revision { problem = "Не удалось получить оформление. Сохранена локальная тема." }
            }
        }
        while state.pending && !stopped {
            let start = revision
            let theme = active
            let payload = AppearancePayload(themeID: theme.id,
                customTheme: NXThemeCatalog.isBuiltIn(theme.id) ? nil : theme, defaultBackground: wallpaper)
            do {
                try await api.putAppearance(payload)
                guard !stopped else { return }
                if revision == start { state.pending = false; persist() }
            } catch {
                if start != revision { continue }
                problem = "Тема применена на телефоне. Синхронизация пока недоступна."
                return
            }
        }
    }
}
