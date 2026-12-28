import Foundation
import XCTest
@testable import Nexus

final class StickerCatalogTests: XCTestCase {
    func testSharedCatalogAndWire() throws {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["NEXUS_PUBLIC_FIXTURES"])
        let root = URL(fileURLWithPath:path)
        let raw = try Data(contentsOf:root.appendingPathComponent("NXExample.json"))
        let catalog = try JSONDecoder().decode(NXPublicCatalog.self, from:raw)
        try catalog.validate()
        XCTAssertThrowsError(try NXPublicCatalog(version:1,packs:catalog.packs+catalog.packs).validate())
        var motion = 0
        for pack in catalog.packs {
            for item in pack.stickers {
                let ref = try XCTUnwrap(pack.ref(for:item))
                XCTAssertNil(ref.key)
                XCTAssertNil(ref.token)
                XCTAssertEqual(ref.stickerIDs,[item.id])
                for hash in Set([item.preview,item.sha256]) {
                    let bytes = try Data(contentsOf:root.appendingPathComponent(hash+".nxasset"))
                    let digest = try XCTUnwrap(NXMediaCipher.sha256(data:bytes))
                    XCTAssertEqual(digest.map{String(format:"%02x",$0)}.joined(),hash)
                    if hash==item.preview {
                        XCTAssertTrue(NXStickerStill.valid(bytes,mime:"image/png"))
                        XCTAssertFalse(NXStickerStill.valid(bytes.dropLast(),mime:"image/png"))
                    } else {
                        motion+=1
                        XCTAssertTrue(NXStickerStill.motion(bytes,width:item.width,height:item.height))
                        XCTAssertFalse(NXStickerStill.motion(bytes,width:item.width+1,height:item.height))
                    }
                }
            }
        }
        XCTAssertGreaterThan(motion,0)
        let first = try XCTUnwrap(catalog.packs.first?.stickers.first)
        XCTAssertTrue(first.matches("ПРИВЕТ"))
        XCTAssertTrue(first.matches("👋"))
        let original = NXPublicPrefs(installed:["1"],favorites:["a"],order:["1"])
        let other = NXPublicPrefs(installed:["1","2"],favorites:["a","b"],order:["1","2"])
        let change = NXPublicPrefs(installed:[],favorites:["c"],order:[])
        XCTAssertEqual(other.applying(change,over:original), NXPublicPrefs(installed:["2"],favorites:["c","b"],order:["2"]))
    }
}
