import CoreTransferable
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Only raster formats reach ImageIO. TGS/Lottie and archives are never interpreted
/// by the client. The public catalog distributes bounded raster derivatives.
struct NXStickerInput: Transferable {
    let bytes: Data
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            guard let bytes = NXStickerRaster.read(file.file, limit: 12 << 20) else {
                throw NXMediaError.tooLarge
            }
            return NXStickerInput(bytes: bytes)
        }
    }
}

final class NXStickerRaster {
    static let maxBytes = 2 << 20
    static let maxFrames = 120
    static let maxDuration = 6.0
    private let source: CGImageSource
    let mime: String
    let width: Int
    let height: Int
    let delays: [Double]
    var animated: Bool { delays.count > 1 }

    static func read(_ file: URL, limit: Int = maxBytes) -> Data? {
        guard file.isFileURL,
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size > 0, size <= limit,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: size + 1), data.count == size else { return nil }
        return data
    }

    /// Do not create a bitmap until compressed bytes, type, canvas, duration
    /// and frame count have been checked. The higher photo limit only applies
    /// to the user-selected, single-frame import path, never incoming media.
    init?(_ data: Data, mime expected: String? = nil, importingPhoto: Bool = false) {
        guard data.count >= 12, data.count <= (importingPhoto ? 12 << 20 : Self.maxBytes) else { return nil }
        let type: UTType
        if data.starts(with: [137,80,78,71,13,10,26,10]) { type = .png }
        else if data.starts(with: [255,216,255]) { type = .jpeg }
        else if data.starts(with: Data("GIF89a".utf8)) || data.starts(with: Data("GIF87a".utf8)) { type = .gif }
        else if data.starts(with: Data("RIFF".utf8)), data.dropFirst(8).starts(with: Data("WEBP".utf8)) {
            type = .webP
        } else if importingPhoto, data.dropFirst(4).starts(with: Data("ftyp".utf8)) {
            type = .heic
        } else { return nil }
        let mime = type.preferredMIMEType ?? ""
        guard expected == nil || expected == mime,
              let input = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(input),
              let detected = UTType(identifier as String), detected.conforms(to: type),
              CGImageSourceGetStatus(input) == .statusComplete else { return nil }
        let count = CGImageSourceGetCount(input)
        guard (1...Self.maxFrames).contains(count) else { return nil }
        let isPhoto = importingPhoto && count == 1
        let bound = isPhoto ? 8192 : 512
        let pixelLimit = isPhoto ? 40_000_000 : 512 * 512
        var width = 0, height = 0
        var delays = [Double]()
        var duration = 0.0
        for index in 0..<count {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(input, index, nil) as? [String: Any],
                  let w = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  let h = properties[kCGImagePropertyPixelHeight as String] as? Int,
                  (1...bound).contains(w), (1...bound).contains(h), w * h <= pixelLimit else { return nil }
            width = max(width, w)
            height = max(height, h)
            let frame = (properties["{WebP}"] ?? properties["{GIF}"] ?? properties["{PNG}"]) as? [String: Any]
            let raw = (frame?["UnclampedDelayTime"] ?? frame?["DelayTime"]) as? NSNumber
            let delay = raw?.doubleValue ?? 0.1
            guard delay.isFinite, delay >= 0 else { return nil }
            let bounded = max(1.0 / 60.0, delay)
            duration += bounded
            guard duration <= Self.maxDuration + 0.001 else { return nil }
            delays.append(bounded)
        }
        if let props = CGImageSourceCopyProperties(input, nil) as? [String: Any],
           let w = props[kCGImagePropertyPixelWidth as String] as? Int,
           let h = props[kCGImagePropertyPixelHeight as String] as? Int {
            guard (1...bound).contains(w), (1...bound).contains(h), w * h <= pixelLimit else { return nil }
            width = max(width, w)
            height = max(height, h)
        }
        self.source = input
        self.mime = mime
        self.width = width
        self.height = height
        self.delays = delays
    }

    func image(index: Int = 0, maxDimension: Int = 512) -> UIImage? {
        guard delays.indices.contains(index) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(512, maxDimension),
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// New custom packs stay within the existing private manifest's PNG/JPEG
    /// contract. Static images are downscaled, metadata stripped, alpha retained.
    static func png(_ image: UIImage) -> Data? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        for side in [CGFloat(512), 352, 288] {
            let ratio = side / max(image.size.width, image.size.height)
            let size = CGSize(width: ceil(image.size.width * ratio), height: ceil(image.size.height * ratio))
            let output = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            if let bytes = output.pngData(), bytes.count <= NXStickerPackLimits.maxStickerBytes { return bytes }
        }
        return nil
    }

    static func customSticker(_ input: Data) -> Data? {
        guard let source = NXStickerRaster(input, importingPhoto: true) else { return nil }
        if !source.animated { return source.image().flatMap { png($0) } }
        // Preserve animation on import. Encode as APNG so older PNG readers see
        // frame one and the encrypted pack protocol needs no new MIME.
        let result = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString,
                                                            source.delays.count, nil) else { return nil }
        CGImageDestinationSetProperties(writer, [kCGImagePropertyPNGDictionary:
            [kCGImagePropertyAPNGLoopCount: 0]] as CFDictionary)
        for (index, delay) in source.delays.enumerated() {
            guard !Task.isCancelled, result.length <= NXStickerPackLimits.maxStickerBytes,
                  let frame = source.image(index: index)?.cgImage else { return nil }
            CGImageDestinationAddImage(writer, frame, [kCGImagePropertyPNGDictionary:
                [kCGImagePropertyAPNGDelayTime: delay]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(writer), result.length <= NXStickerPackLimits.maxStickerBytes,
              NXStickerRaster(result as Data)?.delays.count == source.delays.count else { return nil }
        return result as Data
    }

    /// Preserve the original PNG preview and all frames. Never use a public ID
    /// in an attachment name or in any upload request.
    static func draft(_ bytes: Data, mime: String? = nil, requireAnimation: Bool = false) -> NXMediaDraft? {
        guard let raster = NXStickerRaster(bytes, mime: mime), !requireAnimation || raster.animated,
              let first = raster.image() else { return nil }
        let ext: String
        switch raster.mime {
        case "image/png": ext = "png"
        case "image/gif": ext = "gif"
        case "image/jpeg": ext = "jpg"
        case "image/webp": ext = "webp"
        default: return nil
        }
        let name = "Стикер." + ext
        guard let file = try? MediaOutbox.write(bytes, name: name) else { return nil }
        return NXMediaDraft(kind: .sticker, name: name, mime: raster.mime, localURL: file,
                            width: raster.width, height: raster.height, thumbnail: NXThumbnail.png(from: first))
    }
}

/// One decoder per visible sticker. ImageIO caching is disabled and we
/// retain only the displayed frame. No full-size frame arrays or timers
/// survive leaving the viewport or moving the app to the background.
private actor NXStickerFrames {
    let raster: NXStickerRaster?
    init(_ data: Data, mime: String?) { raster = NXStickerRaster(data, mime: mime) }
    func frame(_ index: Int, pixels: Int) -> (UIImage, Double, Int)? {
        guard let raster, let image = raster.image(index: index, maxDimension: pixels) else { return nil }
        return (image, raster.delays[index], raster.delays.count)
    }
}

struct NXStickerRasterView: View {
    let data: Data
    let size: CGFloat
    var mime: String? = nil
    var play: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var scene
    @Environment(\.displayScale) private var scale
    @State private var visible = false
    @State private var image: UIImage?
    @State private var failed = false

    private struct Request: Equatable {
        let data: Data
        let playing: Bool
    }

    var body: some View {
        let playing = play && visible && scene == .active && !reduced
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(NXColor.textTertiary)
            } else {
                Color.clear
            }
        }
        .frame(width: size, height: size)
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.frame(in: .global).intersects(UIScreen.main.bounds)
        } action: { visible = $0 }
        .task(id: Request(data: data, playing: playing)) {
            failed = false
            let input = data, type = mime
            let decoder = await Task.detached(priority: .userInitiated) { NXStickerFrames(input, mime: type) }.value
            var index = 0
            let pixels = min(512, Int(ceil(size * scale)))
            while !Task.isCancelled {
                let start = ContinuousClock.now
                guard let frame = await decoder.frame(index, pixels: pixels) else {
                    if !Task.isCancelled { failed = true }
                    return
                }
                guard !Task.isCancelled else { return }
                image = frame.0
                guard playing, frame.2 > 1 else { return }
                index = (index + 1) % frame.2
                do { try await Task.sleep(until: start + .seconds(frame.1), clock: .continuous) }
                catch { return }
            }
        }
    }
}
