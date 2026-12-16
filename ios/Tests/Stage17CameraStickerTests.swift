//
//  Stage17CameraStickerTests.swift
//  NEXUSTests
//
//  Stage 17: логика системы стикеров (каталог, наборы, избранное, недавние,
//  URL/файлы, персистентность, миграция старого списка) и чистая политика
//  переключения камеры. LiveKit-комната, реальная камера и рендер эмодзи на
//  Android здесь не проверяются: это device/SDK-уровень (ios/CALLS.md).
//

import AVFoundation
import UIKit
import XCTest
@testable import Nexus

final class Stage17CameraStickerTests: XCTestCase {

    private var directory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "stage17-sticker-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stage17-stickers-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
        defaults = nil
        directory = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeStore(renderBuiltInAssets: Bool = false) -> StickerStore {
        StickerStore(directory: directory,
                     defaults: defaults,
                     renderBuiltInAssets: renderBuiltInAssets)
    }

    private func makeImage() -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32))
        return renderer.image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
    }

    private func builtInSticker(_ id: String) -> Sticker {
        StickerCatalog.builtInSticker(id: id)!
    }

    // MARK: - Каталог

    func testBuiltInCatalogIsStableNonEmptyAndUnique() {
        let packs = StickerCatalog.builtInPacks
        XCTAssertEqual(packs.map(\.id),
                       ["builtin-emotions", "builtin-reactions", "builtin-animals", "builtin-food"])
        XCTAssertEqual(packs.map(\.title), ["Эмоции", "Реакции", "Животные", "Еда"])
        XCTAssertTrue(packs.allSatisfy { $0.emojis.count == 8 })

        let ids = packs.flatMap { $0.recipes.map(\.stickerID) }
        XCTAssertEqual(ids.count, 32)
        XCTAssertEqual(Set(ids).count, ids.count, "id встроенных стикеров должны быть уникальны")
        XCTAssertEqual(ids.first, "builtin-emotions-01")
        XCTAssertEqual(ids.last, "builtin-food-08")

        XCTAssertEqual(StickerCatalog.recipe(forStickerID: "builtin-food-05")?.emoji, "☕️")
        XCTAssertNil(StickerCatalog.recipe(forStickerID: "builtin-emotions-99"))
        XCTAssertNil(StickerCatalog.recipe(forStickerID: "custom-unknown"))

        let store = makeStore()
        XCTAssertEqual(store.packs.count, packs.count, "встроенные паки видны без фото и без сети")
        XCTAssertTrue(store.packs.allSatisfy { $0.builtIn && !$0.stickers.isEmpty && $0.cover != nil })
        XCTAssertEqual(store.packs.first?.stickers.first?.id, "builtin-emotions-01")
    }

    func testStickerFileNamesDistinguishBuiltInAndCustom() {
        XCTAssertEqual(builtInSticker("builtin-emotions-01").fileName, "builtin-emotions-01.png")
        XCTAssertTrue(builtInSticker("builtin-emotions-01").isBuiltIn)

        let custom = Sticker(id: "0f8fad5b-d9cb-469f-a165-70867728950e", addedAt: Date())
        XCTAssertEqual(custom.fileName, "0f8fad5b-d9cb-469f-a165-70867728950e.jpg")
        XCTAssertFalse(custom.isBuiltIn)
    }

    func testStickerImportKeepsPNGTransparencyOnTheWire() throws {
        let size = CGSize(width: 64, height: 64)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.clear(CGRect(origin: .zero, size: size))
            UIColor.systemBlue.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 12, y: 12, width: 40, height: 40))
        }
        let draft = try XCTUnwrap(MediaImport.sticker(image))
        defer { try? FileManager.default.removeItem(at: draft.localURL) }

        XCTAssertEqual(draft.kind, .sticker)
        XCTAssertEqual(draft.mime, "image/png")
        XCTAssertTrue(draft.name.hasSuffix(".png"))
        XCTAssertNotNil(draft.thumbnail, "миниатюра стикера должна помещаться в MLS-конверт")
        let data = try Data(contentsOf: draft.localURL)
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        let decoded = try XCTUnwrap(UIImage(data: data))
        let cgImage = try XCTUnwrap(decoded.cgImage)
        XCTAssertFalse(cgImage.alphaInfo == .none || cgImage.alphaInfo == .noneSkipFirst
                       || cgImage.alphaInfo == .noneSkipLast,
                       "отправляемый стикер должен сохранять альфа-канал")
    }

    func testBuiltInURLGeneratesTransparentPNG512() throws {
        let store = makeStore(renderBuiltInAssets: true)
        let sticker = builtInSticker("builtin-animals-03")
        let url = store.url(for: sticker)
        XCTAssertEqual(url.lastPathComponent, "builtin-animals-03.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let data = try Data(contentsOf: url)
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "встроенный стикер — PNG")
        let image = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(Int(image.size.width), 512)
        XCTAssertEqual(Int(image.size.height), 512)
        // Стикер больше не «фотографическая» плашка: фон прозрачный.
        let cgImage = try XCTUnwrap(image.cgImage)
        XCTAssertFalse(cgImage.alphaInfo == .none || cgImage.alphaInfo == .noneSkipFirst
                       || cgImage.alphaInfo == .noneSkipLast,
                       "встроенный стикер должен иметь альфа-канал")

        // Второй вызов не перерисовывает файл и возвращает тот же путь.
        XCTAssertEqual(store.url(for: sticker), url)
    }

    // MARK: - Наборы

    func testCreateRenameDeleteCustomPack() {
        let store = makeStore()
        XCTAssertNil(store.createPack(title: "   "), "пустое имя набора не создаёт")

        let pack = store.createPack(title: "  Мои котики  ")
        XCTAssertEqual(pack?.title, "Мои котики")
        XCTAssertEqual(pack?.builtIn, false)
        XCTAssertEqual(pack?.stickers ?? [], [])
        XCTAssertNil(pack?.cover)

        let id = pack!.id
        XCTAssertTrue(store.renamePack(id, title: "Котики"))
        XCTAssertEqual(store.pack(withID: id)?.title, "Котики")
        XCTAssertFalse(store.renamePack(id, title: "  "))
        XCTAssertFalse(store.renamePack("custom-unknown", title: "x"))

        // Встроенный набор не переименовать и не удалить.
        XCTAssertFalse(store.renamePack("builtin-emotions", title: "x"))
        XCTAssertFalse(store.deletePack("builtin-emotions"))
        XCTAssertNotNil(store.pack(withID: "builtin-emotions"))

        XCTAssertTrue(store.deletePack(id))
        XCTAssertNil(store.pack(withID: id))
        XCTAssertFalse(store.deletePack(id), "повторное удаление — false")
    }

    func testAddPhotoStickerToPackAndRemove() throws {
        let store = makeStore()
        let pack = try XCTUnwrap(store.createPack(title: "Фото"))

        let sticker = try XCTUnwrap(store.add(makeImage(), to: pack.id))
        XCTAssertFalse(sticker.isBuiltIn)
        XCTAssertEqual(store.pack(withID: pack.id)?.stickers.map(\.id), [sticker.id])
        XCTAssertEqual(store.pack(withID: pack.id)?.cover, sticker)
        let file = store.url(for: sticker)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertGreaterThan(try Data(contentsOf: file).count, 0)

        // Встроенный набор фотографиями не наполняется.
        XCTAssertNil(store.add(makeImage(), to: "builtin-emotions"))
        // Несуществующий пользовательский набор — nil.
        XCTAssertNil(store.add(makeImage(), to: "custom-unknown"))

        // add(image) без набора кладёт в «Мои стикеры» (совместимость с прежним API).
        let defaultSticker = try XCTUnwrap(store.add(makeImage()))
        XCTAssertTrue(store.pack(withID: StickerStore.defaultPackID)?.stickers.contains(defaultSticker) == true)

        store.remove(sticker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(store.pack(withID: pack.id)?.stickers.isEmpty == true)
        XCTAssertNotNil(store.pack(withID: pack.id), "пустой пользовательский набор остаётся")

        // Встроенный стикер remove не удаляет.
        let builtIn = builtInSticker("builtin-reactions-01")
        store.remove(builtIn)
        XCTAssertNotNil(store.sticker(withID: builtIn.id))
    }

    // MARK: - Избранное и недавние

    func testFavoritesAndRecents() {
        let store = makeStore()
        let pack = store.createPack(title: "Фото")!
        let custom = store.add(makeImage(), to: pack.id)!
        let builtIn = builtInSticker("builtin-emotions-02")

        XCTAssertFalse(store.isFavorite(builtIn))
        store.toggleFavorite(builtIn)
        store.toggleFavorite(custom)
        XCTAssertTrue(store.isFavorite(builtIn))
        XCTAssertEqual(store.favoriteStickers.map(\.id), [custom.id, builtIn.id],
                       "избранное хранит порядок добавления")
        store.toggleFavorite(builtIn)
        XCTAssertFalse(store.isFavorite(builtIn))
        XCTAssertEqual(store.favoriteStickers.map(\.id), [custom.id])

        XCTAssertTrue(store.recentStickers.isEmpty)
        store.recordUse(builtIn)
        store.recordUse(custom)
        store.recordUse(builtIn)
        XCTAssertEqual(store.recentStickers.map(\.id), [builtIn.id, custom.id],
                       "повторный выбор поднимает стикер наверх без дублей")

        // Потолок недавних: 24, самые старые вытесняются.
        let all = StickerCatalog.builtInPacks.flatMap { $0.recipes.map(\.stickerID) }
        for id in all {
            store.recordUse(builtInSticker(id))
        }
        XCTAssertEqual(store.recentIDs.count, StickerStore.maxRecents)
        XCTAssertEqual(store.recentIDs.first, all.last)
        XCTAssertFalse(store.recentIDs.contains(all[0]), "самый старый вытеснен")

        // Неизвестный id не попадает в избранное/недавние.
        let ghost = Sticker(id: "custom-ghost", addedAt: Date())
        store.toggleFavorite(ghost)
        store.recordUse(ghost)
        XCTAssertFalse(store.favoriteIDs.contains("custom-ghost"))
        XCTAssertFalse(store.recentIDs.contains("custom-ghost"))

        // Удаление стикера убирает его из избранного и недавних.
        store.toggleFavorite(custom)
        store.recordUse(custom)
        store.remove(custom)
        XCTAssertFalse(store.favoriteIDs.contains(custom.id))
        XCTAssertFalse(store.recentIDs.contains(custom.id))
    }

    // MARK: - Персистентность

    func testStatePersistsAcrossStoreInstances() throws {
        let store = makeStore()
        let pack = try XCTUnwrap(store.createPack(title: "Отпуск"))
        let sticker = try XCTUnwrap(store.add(makeImage(), to: pack.id))
        let builtIn = builtInSticker("builtin-food-02")
        store.toggleFavorite(builtIn)
        store.recordUse(builtIn)
        store.recordUse(sticker)

        let reopened = makeStore()
        XCTAssertEqual(reopened.customPacks.count, 1)
        XCTAssertEqual(reopened.pack(withID: pack.id)?.title, "Отпуск")
        XCTAssertEqual(reopened.pack(withID: pack.id)?.stickers.map(\.id), [sticker.id])
        XCTAssertEqual(reopened.favoriteIDs, [builtIn.id])
        XCTAssertEqual(reopened.recentIDs, [sticker.id, builtIn.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: reopened.url(for: sticker).path))
        XCTAssertEqual(reopened.favoriteStickers.map(\.id), [builtIn.id])
        XCTAssertEqual(reopened.recentStickers.map(\.id), [sticker.id, builtIn.id])

        // Удаление набора чистит ссылки и после перезапуска.
        XCTAssertTrue(reopened.deletePack(pack.id))
        let third = makeStore()
        XCTAssertNil(third.pack(withID: pack.id))
        XCTAssertFalse(third.recentIDs.contains(sticker.id))
        XCTAssertTrue(third.favoriteIDs.contains(builtIn.id), "чужой стикер остаётся в избранном")
    }

    func testCustomStickerWithoutFileIsDroppedOnLoad() throws {
        let store = makeStore()
        let pack = try XCTUnwrap(store.createPack(title: "Фото"))
        let sticker = try XCTUnwrap(store.add(makeImage(), to: pack.id))
        try FileManager.default.removeItem(at: store.url(for: sticker))

        let reopened = makeStore()
        XCTAssertEqual(reopened.pack(withID: pack.id)?.stickers, [])
        XCTAssertNotNil(reopened.pack(withID: pack.id), "набор без файлов остаётся, чтобы в него можно было добавить фото")
    }

    func testLegacySingleListMigratesIntoDefaultPack() throws {
        let legacy = Sticker(id: "11111111-2222-3333-4444-555555555555", addedAt: Date(timeIntervalSince1970: 100))
        // Старый формат: [Sticker] в UserDefaults "stickers.v1" + файл <id>.jpg.
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: directory.appendingPathComponent(legacy.fileName))
        defaults.set(try JSONEncoder().encode([legacy]), forKey: "stickers.v1")

        let store = makeStore()
        let pack = try XCTUnwrap(store.pack(withID: StickerStore.defaultPackID))
        XCTAssertEqual(pack.title, StickerStore.defaultPackTitle)
        XCTAssertEqual(pack.stickers.map(\.id), [legacy.id])
        XCTAssertEqual(pack.stickers.first?.addedAt, legacy.addedAt)
        XCTAssertNil(defaults.data(forKey: "stickers.v1"), "старый ключ удалён после миграции")

        // Повторный запуск не дублирует стикер.
        let reopened = makeStore()
        XCTAssertEqual(reopened.pack(withID: StickerStore.defaultPackID)?.stickers.map(\.id), [legacy.id])
    }
}

// MARK: - Политика переключения камеры (iOS)

final class Stage17CameraFlipPolicyTests: XCTestCase {

    func testFrontToBackToFront() {
        var position: AVCaptureDevice.Position = .front
        // front → back
        let firstTarget = NXLiveKitCameraFlip.target(from: position)
        XCTAssertEqual(firstTarget, .back)
        position = NXLiveKitCameraFlip.resolve(current: position,
                                               requested: firstTarget!,
                                               reported: .back)
        XCTAssertEqual(position, .back)
        // back → front
        let secondTarget = NXLiveKitCameraFlip.target(from: position)
        XCTAssertEqual(secondTarget, .front)
        position = NXLiveKitCameraFlip.resolve(current: position,
                                               requested: secondTarget!,
                                               reported: .front)
        XCTAssertEqual(position, .front)
    }

    func testPositionIsKeptWhenCapturerFailsOrDoesNotConfirm() {
        // Ошибка capturer: resolve не вызывается — позиция прежняя.
        var position: AVCaptureDevice.Position = .front
        XCTAssertEqual(position, .front)

        // Устройство не сообщило позицию — откат.
        position = NXLiveKitCameraFlip.resolve(current: position, requested: .back, reported: nil)
        XCTAssertEqual(position, .front)

        // Устройство осталось на прежней позиции — не успех.
        position = NXLiveKitCameraFlip.resolve(current: position, requested: .back, reported: .front)
        XCTAssertEqual(position, .front)

        // Обратный переход при ошибке тоже не меняет состояние.
        position = .back
        position = NXLiveKitCameraFlip.resolve(current: position, requested: .front, reported: nil)
        XCTAssertEqual(position, .back)
        position = NXLiveKitCameraFlip.resolve(current: position, requested: .front, reported: .back)
        XCTAssertEqual(position, .back)
    }

    func testUnknownPositionCannotBeFlipped() {
        XCTAssertNil(NXLiveKitCameraFlip.target(from: .unspecified))
    }
}
