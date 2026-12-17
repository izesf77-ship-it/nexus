//
//  Stage18StickerPackTests.swift
//  NexusTests
//
//  Stage 18: формат ссылки набора, проверка повреждённых метаданных и
//  шифрование/расшифровка bundle набора. Серверная синхронизация проверяется
//  Go-тестами; здесь — клиентский протокол, общий для iOS и Android.
//

import Foundation
import XCTest
@testable import Nexus

final class Stage18StickerPackTests: XCTestCase {

    private func customRef(id: String = "pack-1234abcd",
                           key: Data? = Data(repeating: 0x42, count: 32),
                           token: String? = "0123456789abcdef0123456789abcdef") -> NXStickerPackRef {
        NXStickerPackRef(id: id, title: "Мой набор", author: "Тест",
                         authorID: "user-1", revision: 1, builtIn: false,
                         stickerIDs: ["s1", "s2"], key: key, token: token)
    }

    func testBuiltInPackReferenceIsValidWithoutSecrets() {
        let ref = NXStickerPackRef(id: "builtin-emotions", title: "Эмоции",
                                   author: "NEXUS", authorID: nil, revision: 1,
                                   builtIn: true, stickerIDs: ["builtin-emotions-01"],
                                   key: nil, token: nil)
        let clean = ref.validated()
        XCTAssertNotNil(clean)
        XCTAssertTrue(clean?.builtIn ?? false)
        XCTAssertNil(clean?.key)
    }

    func testCustomPackReferenceRequiresKeyAndTokenTogether() {
        XCTAssertNotNil(customRef().validated())
        XCTAssertNil(customRef(key: nil, token: "0123456789abcdef").validated())
        XCTAssertNil(customRef(key: Data(repeating: 1, count: 32), token: nil).validated())
        XCTAssertNil(customRef(key: Data(repeating: 1, count: 31)).validated())
        XCTAssertNil(customRef(id: "custom-mine").validated())
        XCTAssertNil(customRef(id: "UPPERCASE-ID").validated())
        var wrongVersion = customRef()
        wrongVersion.v = 99
        XCTAssertNil(wrongVersion.validated())
    }

    func testManifestSealOpenRejectsWrongKeyPackAndTampering() {
        let manifest = NXStickerPackManifest(
            id: "pack-1234abcd",
            title: "Мой набор",
            author: "Тест",
            authorID: "user-1",
            revision: 1,
            createdAt: 1_700_000_000,
            stickers: [
                NXStickerPackItem(id: "s1", mime: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47, 0x01])),
            ],
            shareToken: "0123456789abcdef0123456789abcdef"
        )
        let key = NXStickerPackCrypto.newPackKey()
        guard let sealed = NXStickerPackCrypto.sealManifest(manifest, packKey: key) else {
            return XCTFail("manifest did not seal")
        }
        XCTAssertEqual(NXStickerPackCrypto.openManifest(sealed, packKey: key,
                                                        expectedPackID: manifest.id)?.id,
                       manifest.id)
        XCTAssertNil(NXStickerPackCrypto.openManifest(sealed, packKey: NXStickerPackCrypto.newPackKey(),
                                                      expectedPackID: manifest.id))
        XCTAssertNil(NXStickerPackCrypto.openManifest(sealed, packKey: key,
                                                      expectedPackID: "pack-ffffffff"))
        var tampered = sealed
        tampered[tampered.count - 1] ^= 0x01
        XCTAssertNil(NXStickerPackCrypto.openManifest(tampered, packKey: key,
                                                      expectedPackID: manifest.id))
    }

    func testManifestRejectsDuplicateStickerIDsAndBadMime() {
        let duplicate = NXStickerPackManifest(
            id: "pack-1234abcd", title: "Дубль", author: nil, authorID: nil,
            revision: 1, createdAt: nil,
            stickers: [
                NXStickerPackItem(id: "s1", mime: "image/png", data: Data([1])),
                NXStickerPackItem(id: "s1", mime: "image/png", data: Data([2])),
            ], shareToken: nil)
        XCTAssertNil(duplicate.validated())
        let badMime = NXStickerPackManifest(
            id: "pack-1234abcd", title: "Тип", author: nil, authorID: nil,
            revision: 1, createdAt: nil,
            stickers: [NXStickerPackItem(id: "s1", mime: "application/pdf", data: Data([1]))],
            shareToken: nil)
        XCTAssertNil(badMime.validated())
    }
}
