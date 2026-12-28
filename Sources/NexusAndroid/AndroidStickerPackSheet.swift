//
//  AndroidStickerPackSheet.swift
//  NexusAndroid
//
//  Окно набора, которое открывается по тапу на стикер: название, автор,
//  превью состава, «Добавить набор». Если набор уже в коллекции — состояние
//  «Добавлен» с переходом в панель стикеров и удалением.
//
//  Превью до сохранения получаются по capability-токену из MLS-сообщения
//  (сервер требует и сессию, и токен), а после «Добавить» набор попадает в
//  UserSavedPacks и доступен на всех устройствах аккаунта, включая iOS.
//  Модели и криптография — общие: Core/StickerPacks.swift.
//

import Foundation
import SwiftUI
import NexusCore

struct AndroidStickerPackSheet: View {
    let ref: NXStickerPackRef
    let session: Session
    /// Переход в панель стикеров на этом наборе.
    var onOpenCollection: ((String) -> Void)? = nil

    @Environment(\.dismiss) var dismiss
    @Environment(\.nx) var p

    @State var manifest: NXStickerPackManifest?
    @State var loading = false
    @State var working = false
    @State var errorMessage: String?
    @State var confirmRemove = false

    private var store: AndroidStickerStore { session.stickerStore }
    private var crypto: CryptoPrimitives { RustPrimitives() }

    private var cleanRef: NXStickerPackRef? { ref.validated() }
    private var localPack: AndroidStickerPack? { store.pack(withID: ref.id) }
    private var isAdded: Bool { localPack != nil }

    private var title: String {
        localPack?.title ?? manifest?.title ?? ref.title
    }

    private var authorName: String? {
        let value = localPack?.author ?? manifest?.author ?? ref.author
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private var authorID: String? {
        localPack?.authorID ?? manifest?.authorID ?? ref.authorID
    }

    private var stickerCount: Int {
        localPack?.stickers.count ?? manifest?.stickers.count ?? ref.stickerIDs.count
    }

    private var canAdd: Bool {
        guard let clean = cleanRef, !clean.builtIn else { return false }
        return clean.key != nil && clean.token != nil
    }

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        titleBlock
                        previews
                        if let errorMessage {
                            message(errorMessage, systemImage: "exclamationmark.circle")
                        }
                        actions
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
                }
            }
        }
        .task {
            await loadIfNeeded()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Набор стикеров")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(p.text)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button {
                dismiss()
            } label: {
                Text("Закрыть")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var titleBlock: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(p.field)
                if let cover = localPack?.cover {
                    AndroidStickerImage(store: store, sticker: cover, size: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if let first = manifest?.stickers.first, let image = NXImageTools.image(from: first.data) {
                    image
                        .resizable()
                        .scaledToFill()
                        .frame(width: 60, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 20))
                        .foregroundStyle(p.textTertiary)
                }
            }
            .frame(width: 60, height: 60)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(p.text)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if authorID == session.me?.id, !(authorID ?? "").isEmpty {
                    Text("Ваш набор")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(p.accent)
                } else if let authorName {
                    Text("Автор: \(authorName)")
                        .font(.system(size: 12.5))
                        .foregroundStyle(p.textSecondary)
                        .lineLimit(1)
                }
                Text(ref.builtIn ? "Встроенный набор · \(stickerCount) стикеров"
                                 : "\(stickerCount) стикеров")
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textTertiary)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var previews: some View {
        if let localPack, !localPack.stickers.isEmpty {
            VStack(spacing: 8) {
                ForEach(Array(chunked(Array(localPack.stickers.prefix(40))).enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 8) {
                        ForEach(row) { sticker in
                            AndroidStickerImage(store: store, sticker: sticker, size: 66)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        if row.count < 4 { Spacer(minLength: 0) }
                    }
                }
            }
        } else if let manifest, !manifest.stickers.isEmpty {
            VStack(spacing: 8) {
                ForEach(Array(chunked(manifest.stickers).enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 8) {
                        ForEach(row, id: \.id) { item in
                            AndroidStickerBytesImage(data: item.data, size: 66)
                        }
                        if row.count < 4 { Spacer(minLength: 0) }
                    }
                }
            }
        } else if loading {
            HStack {
                Spacer()
                ProgressView().tint(p.accent)
                Spacer()
            }
            .padding(.vertical, 20)
        } else if !ref.builtIn {
            Text("Превью появятся, когда набор загрузится с сервера.")
                .font(.system(size: 12))
                .foregroundStyle(p.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Ряды по четыре, как в пикере: LazyVGrid в SkipUI есть не везде
    /// (см. комментарий в AndroidStickerPicker).
    private func chunked<T>(_ items: [T]) -> [[T]] {
        stride(from: 0, to: items.count, by: 4).map {
            Array(items[$0..<min($0 + 4, items.count)])
        }
    }

    @ViewBuilder
    private var actions: some View {
        if isAdded {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(p.accent)
                Text("Добавлен")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(p.text)
                Spacer()
            }
            if let onOpenCollection {
                Button {
                    let id = ref.id
                    dismiss()
                    onOpenCollection(id)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Открыть в стикерах")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(p.accentText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
                    .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            if localPack?.isSavedCollectionPack == true {
                if confirmRemove {
                    HStack(spacing: 10) {
                        Text("Убрать «\(title)» из коллекции?")
                            .font(.system(size: 12.5))
                            .foregroundStyle(p.textSecondary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        Button {
                            confirmRemove = false
                            Task { await removeLocalPack() }
                        } label: {
                            Text("Убрать")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(p.danger)
                        }
                        .buttonStyle(.plain)
                        Button {
                            confirmRemove = false
                        } label: {
                            Text("Отмена")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(p.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(p.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Button {
                        confirmRemove = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "trash")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("Удалить из коллекции")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                        .foregroundStyle(p.danger)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                    }
                    .buttonStyle(.plain)
                }
            }
        } else if canAdd {
            Button {
                Task { await addPack() }
            } label: {
                HStack(spacing: 8) {
                    if working || loading {
                        ProgressView().tint(p.accentText)
                    }
                    Text(loading ? "Загружаем…" : (working ? "Сохраняем…" : "Добавить набор"))
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundStyle(p.accentText)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(working || loading)
        } else {
            message("Набор недоступен для сохранения: отправитель не опубликовал его.", systemImage: "icloud.slash")
        }
    }

    private func message(_ text: String, systemImage: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .semibold))
            Text(text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(p.textSecondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @MainActor
    private func loadIfNeeded() async {
        if localPack != nil { return }
        guard let clean = cleanRef, !clean.builtIn,
              let key = clean.key, let token = clean.token else { return }
        loading = true
        defer { loading = false }
        do {
            let bundle = try await session.api.stickerPackBundle(packID: clean.id, token: token)
            guard let opened = NXStickerPackCrypto.openManifest(bundle.data,
                                                                packKey: key,
                                                                expectedPackID: clean.id) else {
                errorMessage = "Не удалось расшифровать набор"
                return
            }
            guard opened.stickers.allSatisfy({ NXStickerStill.valid($0.data, mime: $0.mime) }) else {
                errorMessage = "Недопустимый формат стикеров"
                return
            }
            manifest = opened
            errorMessage = nil
        } catch let error as APIError where error.code == "not_found" {
            errorMessage = "Набор недоступен на сервере"
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = "Не удалось загрузить набор. Нажмите «Добавить набор», чтобы повторить попытку."
        }
    }

    @MainActor
    private func addPack() async {
        guard !working, !loading, localPack == nil else { return }
        errorMessage = nil
        guard let clean = cleanRef, let key = clean.key, let token = clean.token else {
            errorMessage = "Набор недоступен для сохранения"
            return
        }
        working = true
        defer { working = false }
        do {
            var loaded = manifest
            if loaded == nil {
                let bundle = try await session.api.stickerPackBundle(packID: clean.id, token: token)
                guard let opened = NXStickerPackCrypto.openManifest(bundle.data,
                                                                    packKey: key,
                                                                    expectedPackID: clean.id) else {
                    errorMessage = "Не удалось расшифровать набор"
                    return
                }
                loaded = opened
                guard opened.stickers.allSatisfy({ NXStickerStill.valid($0.data, mime: $0.mime) }) else {
                errorMessage = "Недопустимый формат стикеров"
                return
            }
            manifest = opened
            }
            guard let manifest = loaded, manifest.id == clean.id else {
                errorMessage = "Набор повреждён"
                return
            }
            guard let userID = session.me?.id,
                  let seed = session.stickerAccountSeed,
                  let accountKey = NXStickerPackCrypto.deriveAccountKey(seed: seed, userID: userID, crypto: crypto),
                  let keyWrap = NXStickerPackCrypto.wrapPackKey(key, accountKey: accountKey,
                                                                userID: userID, packID: clean.id,
                                                                crypto: crypto) else {
                errorMessage = AndroidStickerStore.SyncError.noAccountKey.errorDescription
                return
            }
            let result = try await session.api.stickerPackSave(packID: clean.id, token: token, keyWrap: keyWrap)
            guard store.importRemotePack(manifest: manifest,
                                         owner: result.role == "owner",
                                         packKey: key,
                                         token: token,
                                         serverAvailable: true) != nil else {
                errorMessage = "Не удалось сохранить набор на устройстве"
                return
            }
            errorMessage = nil
        } catch let error as APIError {
            if error.code == "not_found" {
                errorMessage = "Набор больше недоступен на сервере"
            } else {
                errorMessage = error.errorDescription ?? "Не удалось сохранить набор"
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "Не удалось сохранить набор"
        }
    }

    @MainActor
    private func removeLocalPack() async {
        guard let pack = localPack, !working else { return }
        working = true
        defer { working = false }
        do {
            if pack.isSavedCollectionPack {
                try await session.api.stickerPackRemoveSaved(packID: pack.id)
            } else if pack.packKey != nil {
                try await session.api.stickerPackDelete(packID: pack.id)
            }
            _ = store.deletePack(pack.id)
            manifest = nil
        } catch let error as APIError where error.code == "not_found" {
            _ = store.deletePack(pack.id)
            manifest = nil
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "Не удалось удалить набор"
        }
    }
}

/// Превью стикера из байтов manifest до сохранения набора.
struct AndroidStickerBytesImage: View {
    let data: Data
    let size: CGFloat

    var body: some View {
        Group {
            if let image = NXImageTools.image(from: data) {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.gray.opacity(0.15))
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
