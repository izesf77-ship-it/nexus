//
//  AppearanceSync.swift
//  NEXUS
//
//  Тема — личный выбор, а не настройка телефона. Поэтому выбранное
//  оформление уезжает на сервер и возвращается на другом устройстве.
//  Обмен идёт пакетом темы, а не набором полей: сервер не должен знать,
//  что такое радиус пузыря, и переживёт любую новую версию формата.
//

import Foundation

final class AppearanceSync {
    static let shared = AppearanceSync()

    private let defaults = UserDefaults.standard
    private var api: APIClient?
    private var pushTask: Task<Void, Never>?
    private var applyingRemote = false

    /// Пока человек не вошёл, отправлять нечего и некуда.
    var isSignedIn = false

    private enum Keys {
        static let pending = "appearance.pending"
    }

    private init() {}

    func attach(_ api: APIClient) {
        self.api = api
    }

    /// Локальное изменение: отправляем с задержкой, чтобы перетаскивание
    /// слайдера не превратилось в десятки запросов.
    func schedulePush() {
        guard api != nil, isSignedIn, !applyingRemote else { return }
        defaults.set(true, forKey: Keys.pending)
        pushTask?.cancel()
        pushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            await self?.push()
        }
    }

    func push() async {
        guard let api, isSignedIn else { return }
        let active = NXThemeStore.shared.active
        let payload = AppearancePayload(
            themeID: active.id,
            customTheme: NXThemeCatalog.isBuiltIn(active.id) ? nil : active,
            defaultBackground: NXSettings.defaultChatBackground
        )
        do {
            try await api.putAppearance(payload)
            defaults.set(false, forKey: Keys.pending)
        } catch {
            // Нет сети — это нормально. Флаг остаётся, и следующий запуск
            // отправит локальный выбор вместо того, чтобы затереть его
            // старой серверной копией.
        }
    }

    /// Вызывается после входа и при запуске с живой сессией.
    func pull() async {
        guard let api, isSignedIn else { return }

        if defaults.bool(forKey: Keys.pending) {
            await push()
            return
        }

        do {
            let remote = try await api.appearance()
            guard let payload = remote.appearance else { return }

            applyingRemote = true
            defer { applyingRemote = false }

            await MainActor.run {
                if let custom = payload.customTheme,
                   !NXThemeCatalog.isBuiltIn(custom.id),
                   (try? custom.validate()) != nil {
                    NXThemeStore.shared.adoptRemote(custom)
                }
                if let theme = NXThemeStore.shared.theme(id: payload.themeID) {
                    NXThemeStore.shared.apply(theme)
                }
                NXSettings.defaultChatBackground = payload.defaultBackground
            }
        } catch {
            // Старый сервер или нет сети: локальное оформление продолжает
            // работать, ничего не сбрасываем.
        }
    }
}
