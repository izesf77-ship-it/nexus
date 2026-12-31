import XCTest
import SwiftUI
import UIKit
@testable import Nexus

final class PublicStickerTests: XCTestCase {
    // Created by electron/public-stickers.cjs with an artificial recovery seed.
    func testDesktopSealedPreferences() throws {
        let user = "01J8Z9K3M4N5P6Q7R8S9T0V1W2"
        let box = try XCTUnwrap(Data(base64Encoded:"xJ27KN7IvEllooOKAooKr0B+DMzORZJB5C21y9lYFPTdmlYEGzUpfBK3NGktSusyzMB+2RQqsB7BJk8psYsDmSVrmHNl8fx0+ltLp8Ypc1XoogOVtgipWe9E3w1vQCN2fiGa76WJd4MAVg2IDU7jCHrR7QfOlDOw3pxx72xI9snOeKdhPadSmiOhA2itIe+5t4JoIz7Zm0aLT3kPPw=="))
        let crypto = CryptoKitPrimitives()
        let key = try XCTUnwrap(NXStickerPackCrypto.deriveAccountKey(seed:Data(repeating:42,count:32),userID:user,crypto:crypto))
        let plain = try XCTUnwrap(crypto.chachaOpen(key:key,nonce:Data(box.prefix(12)),aad:Data(("nexus-sticker-library-v1|"+user).utf8),sealed:Data(box.dropFirst(12))))
        let value = try JSONDecoder().decode(NXPublicPrefs.self,from:plain).validated()
        XCTAssertEqual(value.installed, ["builtin-public-ru-daily"])
        XCTAssertEqual(value.order, value.installed)
        XCTAssertEqual(value.favorites, ["nx-662c3018a9a4f2722f661cebe89045f1"])
    }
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
                ink:dark ? .white : .black,muted:dark ? .white.opacity(0.64) : .black.opacity(0.58),
                background:dark ? Color(red:0.11,green:0.12,blue:0.16) : Color.white,
                field:dark ? Color.white.opacity(0.10) : Color.gray.opacity(0.10),
                personal:{},emoji:{_ in},send:{_,_ in})
            var dock = panel
            dock.inline = true
            // A bright wallpaper makes a missing safe-area background visible.
            let surface = ZStack {
                Color.red.ignoresSafeArea()
                GeometryReader { area in
                    VStack(spacing: 0) {
                        Spacer()
                        dock.frame(height: area.size.height * 0.39)
                    }
                }
            }
            let host=UIHostingController(rootView:surface)
            host.additionalSafeAreaInsets.bottom = 34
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
            let pixel = try XCTUnwrap(CGContext(data:nil,width:1,height:1,bitsPerComponent:8,
                bytesPerRow:4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
            let cg = try XCTUnwrap(image.cgImage)
            func rgb(_ distance: CGFloat) throws -> [Int] {
                let rect = CGRect(x:image.size.width/2 * image.scale,
                    y:(image.size.height-distance)*image.scale,width:1,height:1)
                let sample = try XCTUnwrap(cg.cropping(to:rect))
                pixel.draw(sample,in:CGRect(x:0,y:0,width:1,height:1))
                let bytes = try XCTUnwrap(pixel.data).assumingMemoryBound(to:UInt8.self)
                return (0..<3).map { Int(bytes[$0]) }
            }
            let bottom = try rgb(4)
            let edge = try rgb(host.view.safeAreaInsets.bottom + 2)
            XCTAssertLessThan(abs(bottom[0]-bottom[1]),40,"Wallpaper visible under sticker keyboard")
            for c in 0..<3 {
                XCTAssertLessThan(abs(bottom[c]-edge[c]),12,"Visible seam below tabs")
            }
            let attachment=XCTAttachment(image:image)
            attachment.name="NexusStickers-"+style
            attachment.lifetime = .keepAlways
            add(attachment)
            window.isHidden=true
        }
    }
}
