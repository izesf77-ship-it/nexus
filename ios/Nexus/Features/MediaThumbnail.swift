//
//  MediaThumbnail.swift
//  NEXUS
//
//  Миниатюры и квадратная обрезка. Живут отдельно от NXMediaCipher: сам формат
//  NXMF общий с Android, а рисование картинок платформенное (UIImage здесь,
//  Bitmap в `Sources/NexusAndroid/AndroidMediaImage.swift`).
//

import UIKit

enum NXThumbnail {
    /// A small JPEG for the bubble. The cap is a protocol requirement, not a
    /// cosmetic one: the descriptor must fit in one MLS envelope.
    static func jpeg(from image: UIImage,
                     maxDimension: CGFloat = 320,
                     limit: Int = NXMediaLimits.thumbnailBytes) -> Data? {
        var dimension = maxDimension
        var best: Data?
        for _ in 0..<3 {
            let resized = scaled(image, maxDimension: dimension)
            for quality in [0.7, 0.55, 0.4, 0.28] as [CGFloat] {
                guard let data = resized.jpegData(compressionQuality: quality) else { continue }
                if best == nil || data.count < (best?.count ?? .max) { best = data }
                if data.count <= limit { return data }
            }
            dimension *= 0.72
        }
        return best
    }

    /// Прозрачная PNG-миниатюра для стикеров. JPEG залил бы альфу чёрным,
    /// поэтому здесь PNG; если он не влезает в лимит MLS-конверта,
    /// уменьшаем сторону, а не меняем формат. `nil` — вызывающий код может
    /// откатиться на JPEG, но только как осознанный fallback.
    static func png(from image: UIImage,
                    maxDimension: CGFloat = 240,
                    limit: Int = NXMediaLimits.thumbnailBytes) -> Data? {
        var dimension = max(maxDimension, 1)
        for _ in 0..<5 {
            let resized = scaled(image, maxDimension: dimension, opaque: false)
            if let data = resized.pngData(), data.count <= limit { return data }
            dimension *= 0.72
            if dimension < 24 { break }
        }
        return nil
    }

    static func square(_ image: UIImage, side: CGFloat = 320) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let scale = max(side / max(image.size.width, 1), side / max(image.size.height, 1))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let origin = CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2)
            image.draw(in: CGRect(origin: origin, size: size))
        }
    }

    static func scaled(_ image: UIImage, maxDimension: CGFloat, opaque: Bool = true) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: floor(image.size.width * scale),
                            height: floor(image.size.height * scale))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = opaque
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
