import XCTest
import SwiftUI
import UIKit
@testable import Nexus

final class PublicStickerTests: XCTestCase {
    func testLibraryConflictAndSearch() throws {
        let start=NXPublicPrefs(installed:["a"],favorites:["a"],order:["a"])
        let latest=NXPublicPrefs(installed:["a","b"],favorites:["a","b"],order:["a","b"])
        let edited=NXPublicPrefs(installed:["a"],favorites:["c"],order:["a"])
        XCTAssertEqual(latest.applying(edited,over:start).favorites,["c","b"])
        XCTAssertThrowsError(try NXPublicPrefs(installed:["x","x"]).validated())
        XCTAssertFalse(NXStickerStill.valid(Data(repeating:0,count:600000),mime:"image/png"))
        XCTAssertFalse(NXStickerStill.motion(Data(repeating:0,count:120),width:512,height:512))
    }

    @MainActor func testCatalogAndScreenshots() async throws {
        let bundle=Bundle(for:Self.self)
        let input=try XCTUnwrap(bundle.url(forResource:"NXExample",withExtension:"json"))
        let data=try Data(contentsOf:input)
        let doc=try JSONDecoder().decode(NXPublicCatalog.self,from:data)
        try doc.validate()
        let item=try XCTUnwrap(doc.packs.first?.stickers.first)
        XCTAssertTrue(item.matches("ПРИВЕТ"))
        XCTAssertTrue(item.matches("👋"))
        let owner=UUID().uuidString
        let seed=Data(repeating:0x41,count:32)
        let lib=NXPublicLibrary(api:APIClient(baseURL:URL(string:"http://127.0.0.1:1")!),owner:owner,seed:seed,crypto:CryptoKitPrimitives())
        let digest=try XCTUnwrap(NXMediaCipher.sha256(data:Data(owner.utf8))).map { String(format:"%02x",$0) }.joined()
        let directory=try NexusPaths.appDirectory().appendingPathComponent("stickers-public-v1/"+digest)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:directory) }
        try data.write(to:directory.appendingPathComponent("catalog.json"))
        for pack in doc.packs {
            for sticker in pack.stickers {
                for hash in Set([sticker.sha256,sticker.preview]) {
                    let src=try XCTUnwrap(bundle.url(forResource:hash,withExtension:"nxasset"))
                    try Data(contentsOf:src).write(to:directory.appendingPathComponent(hash))
                }
                let png=try await lib.asset(sticker,preview:true,offline:true)
                let ref=try XCTUnwrap(pack.ref(for:sticker))
                XCTAssertEqual(ref.stickerIDs,[sticker.id])
                if sticker.format=="webp" {
                    let upgrade=await lib.upgrade(png,ref:ref)
                    let motion=try XCTUnwrap(upgrade)
                    XCTAssertNotNil(NXStickerRaster(motion))
                    let wrong=await lib.upgrade(Data([0]),ref:ref)
                    XCTAssertNil(wrong)
                }
            }
        }
        lib.record(item.id)
        XCTAssertEqual(lib.recent(),[item.id])
        let old=try Data(contentsOf:directory.appendingPathComponent("preferences"))
        XCTAssertNil(old.range(of:Data(item.id.utf8)))
        for style in ["light","dark"] {
            let dark=style=="dark"
            let panel=NXPublicStickerPanel(library:lib,initial:nil,accent:dark ? .mint : .blue,
                ink:dark ? .white : .black,muted:.secondary,background:dark ? Color.black : Color.white,
                field:dark ? Color.white.opacity(0.10) : Color.gray.opacity(0.10),
                personal:{},emoji:{_ in},send:{_,_ in})
            let host=UIHostingController(rootView:panel)
            let window=UIWindow(frame:CGRect(x:0,y:0,width:393,height:852))
            window.overrideUserInterfaceStyle=dark ? .dark : .light
            window.rootViewController=host
            window.isHidden=false
            host.view.frame=window.bounds
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds:1_300_000_000)
            let image=UIGraphicsImageRenderer(bounds:host.view.bounds).image { _ in
                host.view.drawHierarchy(in:host.view.bounds,afterScreenUpdates:true)
            }
            let attachment=XCTAttachment(image:image)
            attachment.name="NexusStickers-"+style
            attachment.lifetime = .keepAlways
            add(attachment)
            window.isHidden=true
        }
    }
}
