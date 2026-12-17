//
//  AndroidStickerSync.swift
//  NexusAndroid
//
//  Стикерные наборы в аккаунте (UserSavedPacks): синхронизация коллекции,
//  публикация своего набора перед отправкой и удаление из коллекции.
//  Формат/криптография — общий с iOS `Core/StickerPacks.swift`: тот же
//  packID, тот же manifest, тот же ключ, выведенный из account seed.
//
//  Вынесено в extension Session, чтобы не менять сетевой слой сообщений:
//  отправка стикера остаётся `Session.sendSticker(data:pack:)` и идёт тем же
//  MLS-путём, что и раньше, а метаданные набора — необязательное поле
//  MLS-payload (NXStickerPackRef).
//

import Foundation
import NexusCore

extension Session {
    private var stickerCrypto: CryptoPrimitives { RustPrimitives() }

    /// Метаданные набора для MLS-сообщения. Свой набор сначала публикуется
    /// (или обновляется) на сервере; встроенный — без сети. Ошибка публикации
    /// не отменяет отправку стикера: сообщение уйдёт с тем, что уже известно
    /// локально, а окно набора честно покажет недоступность.
    func stickerPackRef(for pack: AndroidStickerPack?) async -> NXStickerPackRef? {
        guard let pack else { return nil }
        let store = AndroidStickerStore.shared
        if pack.isOwnedCustomPack, let userID = me?.id {
            let name = me?.displayName ?? me?.username
            if let published = try? await store.publishPack(pack.id,
                                                            api: api,
                                                            accountSeed: stickerAccountSeed,
                                                            userID: userID,
                                                            author: name,
                                                            crypto: stickerCrypto) {
                return store.packRef(for: published)
            }
        }
        return store.packRef(for: pack)
    }

    /// Синхронизирует личную коллекцию наборов с аккаунтом. Вызывается при
    /// открытии панели стикеров: на новом устройстве сохранённые наборы
    /// подтягиваются из UserSavedPacks.
    public func syncStickerPacks() async {
        guard let userID = me?.id else { return }
        _ = await AndroidStickerStore.shared.syncSavedPacks(api: api,
                                                            accountSeed: stickerAccountSeed,
                                                            userID: userID,
                                                            crypto: stickerCrypto)
    }

    /// Удаление набора из коллекции: сохранённый чужой набор убирается из
    /// аккаунта, свой — вместе с серверной копией. Локальная копия удаляется
    /// только после успеха (или если сервер уже не знает набор).
    public func removeStickerPack(_ pack: AndroidStickerPack) async -> Bool {
        let store = AndroidStickerStore.shared
        guard !pack.builtIn else { return false }
        do {
            if pack.isSavedCollectionPack {
                try await api.stickerPackRemoveSaved(packID: pack.id)
            } else if pack.packKey != nil {
                try await api.stickerPackDelete(packID: pack.id)
            }
            _ = store.deletePack(pack.id)
            return true
        } catch let error as APIError where error.code == "not_found" {
            _ = store.deletePack(pack.id)
            return true
        } catch {
            self.error = Session.describe(error)
            return false
        }
    }
}
