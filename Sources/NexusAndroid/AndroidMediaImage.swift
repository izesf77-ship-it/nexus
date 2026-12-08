//
//  AndroidMediaImage.swift
//  NexusAndroid
//
//  Картинки на Android: декодирование, уменьшение, миниатюры и квадратная
//  обрезка. Формат NXMF общий с iOS (`Core/MediaCipher.swift`), а вот рисование
//  платформенное: на Apple — UIGraphicsImageRenderer, здесь — android.graphics
//  Bitmap. Поэтому файл лежит в Android-таргете, а не в NexusCore.
//
//  Показ изображения не требует Bitmap: SkipUI принимает `UIImage(data:)`,
//  который на Android рисует Compose. Bitmap нужен только там, где картинку
//  надо именно пересчитать — миниатюра в 24 КиБ и квадрат для стикера.
//

import Foundation
import SwiftUI

#if os(Android)
import android.graphics.Bitmap
import android.graphics.BitmapFactory
#endif

enum NXImageTools {
    /// Картинка для `Image(uiImage:)`. На обеих платформах SkipUI умеет
    /// собрать UIImage из байтов, поэтому ветвиться здесь не нужно.
    static func image(from data: Data) -> Image? {
        guard let decoded = UIImage(data: data) else { return nil }
        return Image(uiImage: decoded)
    }

    #if os(Android)
    static func bitmap(from data: Data) -> Bitmap? {
        let bytes = data.platformValue
        guard bytes.size > 0 else { return nil }
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
    }

    static func jpeg(_ bitmap: Bitmap, quality: Int) -> Data? {
        let stream = java.io.ByteArrayOutputStream()
        let ok = bitmap.compress(Bitmap.CompressFormat.JPEG, quality, stream)
        guard ok else { return nil }
        return Data(platformValue: stream.toByteArray())
    }

    static func dimensions(of data: Data) -> (width: Int, height: Int)? {
        guard let bitmap = bitmap(from: data) else { return nil }
        return (Int(bitmap.width), Int(bitmap.height))
    }

    /// Пропорциональное уменьшение по длинной стороне. `null` вместо апскейла:
    /// растягивать маленькую картинку нельзя, она станет мылом.
    static func scaled(_ source: Bitmap, maxDimension: Int) -> Bitmap {
        let width = Int(source.width)
        let height = Int(source.height)
        let longest = max(width, height)
        guard longest > maxDimension, longest > 0 else { return source }
        let ratio = Double(maxDimension) / Double(longest)
        let targetWidth = max(1, Int((Double(width) * ratio).rounded()))
        let targetHeight = max(1, Int((Double(height) * ratio).rounded()))
        return Bitmap.createScaledBitmap(source, targetWidth, targetHeight, true)
    }

    /// Квадрат по центру: стикер не должен сплющиваться.
    static func square(_ source: Bitmap, side: Int) -> Bitmap {
        let width = Int(source.width)
        let height = Int(source.height)
        let edge = min(width, height)
        guard edge > 0 else { return source }
        let x = (width - edge) / 2
        let y = (height - edge) / 2
        let cropped = Bitmap.createBitmap(source, x, y, edge, edge)
        return Bitmap.createScaledBitmap(cropped, side, side, true)
    }

    /// Поворот кадра по метаданным ролика. MediaMetadataRetriever отдаёт
    /// картинку в ориентации матрицы, а не экрана, поэтому вертикальное
    /// видео без этого поворота приезжает в чат лежащим на боку.
    static func rotated(_ source: Bitmap, degrees: Int) -> Bitmap {
        let normalized = ((degrees % 360) + 360) % 360
        guard normalized != 0 else { return source }
        let matrix = android.graphics.Matrix()
        matrix.postRotate(Float(normalized))
        return Bitmap.createBitmap(source, 0, 0,
                                   Int(source.width), Int(source.height),
                                   matrix, true)
    }

    /// Миниатюра, которая обязана влезть в один MLS-конверт. Как и на iOS,
    /// сначала уменьшаем сторону, потом роняем качество, и берём первый
    /// вариант, который уложился в лимит.
    static func thumbnail(from data: Data, maxDimension: Int, limit: Int) -> Data? {
        guard let source = bitmap(from: data) else { return nil }
        var dimension = maxDimension
        var best: Data?
        for _ in 0..<3 {
            let resized = scaled(source, maxDimension: dimension)
            for quality in [70, 55, 40, 28] {
                guard let encoded = jpeg(resized, quality: quality) else { continue }
                if best == nil || encoded.count < (best?.count ?? .max) { best = encoded }
                if encoded.count <= limit { return encoded }
            }
            dimension = Int(Double(dimension) * 0.72)
        }
        return best
    }

    static func squareJPEG(from data: Data, side: Int, quality: Int) -> Data? {
        guard let source = bitmap(from: data) else { return nil }
        return jpeg(square(source, side: side), quality: quality)
    }

    /// Полноразмерный JPEG: галерея может отдать PNG, WebP или HEIC, а
    /// дескриптор обещает получателю `image/jpeg`. Перекодирование заодно
    /// снимает EXIF с координатами — в чужой чат он ехать не должен.
    static func fullJPEG(from data: Data, maxDimension: Int) -> Data? {
        guard let source = bitmap(from: data) else { return nil }
        return jpeg(scaled(source, maxDimension: maxDimension), quality: 88)
    }
    #else
    // Ветка нужна только для iOS-прохода сборки Android-таргета, когда Skip
    // вытаскивает метаданные. На устройстве она не исполняется.
    static func dimensions(of data: Data) -> (width: Int, height: Int)? {
        guard let image = UIImage(data: data) else { return nil }
        return (Int(image.size.width), Int(image.size.height))
    }

    static func thumbnail(from data: Data, maxDimension: Int, limit: Int) -> Data? {
        nil
    }

    static func squareJPEG(from data: Data, side: Int, quality: Int) -> Data? {
        nil
    }

    static func fullJPEG(from data: Data, maxDimension: Int) -> Data? {
        nil
    }
    #endif
}
