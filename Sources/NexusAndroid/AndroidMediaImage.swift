//
//  AndroidMediaImage.swift
//  NexusAndroid
//
//  Картинки на Android: декодирование, уменьшение, миниатюры и квадратная
//  обрезка. Формат NXMF общий с iOS (`Core/MediaCipher.swift`), а вот рисование
//  платформенное — и оно живёт в Kotlin (`MediaBridge`), потому что нативный
//  Swift не может импортировать android.graphics.Bitmap.
//
//  Через границу Swift↔Kotlin ходят только пути к файлам: JVM-массив байт не
//  превращается в Data без моста. Поэтому каждая операция — это «положи байты
//  во временный файл, попроси Kotlin пересчитать, прочитай результат».
//
//  Показ изображения не требует ничего из этого: SkipUI принимает
//  `UIImage(data:)`, который на Android рисует Compose. Пересчёт нужен только
//  для миниатюры в 24 КиБ, квадрата для стикера и честных размеров в
//  дескрипторе.
//

import Foundation
import SwiftUI

enum NXImageTools {
    /// Картинка для `Image(uiImage:)`. На обеих платформах SkipUI умеет
    /// собрать UIImage из байтов, поэтому ветвиться здесь не нужно.
    static func image(from data: Data) -> Image? {
        guard let decoded = UIImage(data: data) else { return nil }
        return Image(uiImage: decoded)
    }

    static func dimensions(of data: Data) -> (width: Int, height: Int)? {
        #if os(Android)
        guard let source = temporary(data, name: "size.bin") else { return nil }
        defer { try? FileManager.default.removeItem(at: source) }
        return AndroidBridge.imageSize(source.path)
        #else
        guard let image = UIImage(data: data) else { return nil }
        return (Int(image.size.width), Int(image.size.height))
        #endif
    }

    /// Миниатюра, которая обязана влезть в один MLS-конверт. Kotlin сам
    /// понижает качество, пока файл не уложится в лимит.
    static func thumbnail(from data: Data, maxDimension: Int, limit: Int) -> Data? {
        #if os(Android)
        guard let source = temporary(data, name: "thumb-in.bin") else { return nil }
        defer { try? FileManager.default.removeItem(at: source) }
        let destination = temporaryURL(name: "thumb-out.jpg")
        defer { try? FileManager.default.removeItem(at: destination) }
        guard AndroidBridge.thumbnailJpeg(source.path, destination.path,
                                          maxDimension: maxDimension, limit: limit) else { return nil }
        return try? Data(contentsOf: destination)
        #else
        guard let image = UIImage(data: data) else { return nil }
        return image.jpegData(compressionQuality: 0.7)
        #endif
    }

    static func squareJPEG(from data: Data, side: Int, quality: Int) -> Data? {
        #if os(Android)
        guard let source = temporary(data, name: "square-in.bin") else { return nil }
        defer { try? FileManager.default.removeItem(at: source) }
        let destination = temporaryURL(name: "square-out.jpg")
        defer { try? FileManager.default.removeItem(at: destination) }
        guard AndroidBridge.squareJpeg(source.path, destination.path,
                                       side: side, quality: quality) else { return nil }
        return try? Data(contentsOf: destination)
        #else
        guard let image = UIImage(data: data) else { return nil }
        return image.jpegData(compressionQuality: CGFloat(quality) / 100)
        #endif
    }

    /// Квадрат-стикер, сохраняющий прозрачность (PNG).
    static func squarePNG(from data: Data, side: Int) -> Data? {
        #if os(Android)
        guard let source = temporary(data, name: "square-alpha-in.bin") else { return nil }
        defer { try? FileManager.default.removeItem(at: source) }
        let destination = temporaryURL(name: "square-alpha-out.png")
        defer { try? FileManager.default.removeItem(at: destination) }
        guard AndroidBridge.squarePng(source.path, destination.path, side: side) else { return nil }
        return try? Data(contentsOf: destination)
        #else
        return nil
        #endif
    }

    /// Миниатюра стикера с альфа-каналом; уменьшает сторону, пока PNG не
    /// влезет в лимит MLS-конверта.
    static func thumbnailPNG(from data: Data, maxDimension: Int, limit: Int) -> Data? {
        #if os(Android)
        guard let source = temporary(data, name: "thumb-alpha-in.bin") else { return nil }
        defer { try? FileManager.default.removeItem(at: source) }
        let destination = temporaryURL(name: "thumb-alpha-out.png")
        defer { try? FileManager.default.removeItem(at: destination) }
        guard AndroidBridge.thumbnailPng(source.path, destination.path,
                                         maxDimension: maxDimension, limit: limit) else { return nil }
        return try? Data(contentsOf: destination)
        #else
        return nil
        #endif
    }

    /// Полноразмерный JPEG: галерея может отдать PNG, WebP или HEIC, а
    /// дескриптор обещает получателю `image/jpeg`. Перекодирование заодно
    /// снимает EXIF с координатами — в чужой чат он ехать не должен.
    static func fullJPEG(from data: Data, maxDimension: Int) -> Data? {
        #if os(Android)
        guard let source = temporary(data, name: "full-in.bin") else { return nil }
        defer { try? FileManager.default.removeItem(at: source) }
        let destination = temporaryURL(name: "full-out.jpg")
        defer { try? FileManager.default.removeItem(at: destination) }
        guard AndroidBridge.resizeJpeg(source.path, destination.path,
                                       maxDimension: maxDimension, quality: 88) else { return nil }
        return try? Data(contentsOf: destination)
        #else
        guard let image = UIImage(data: data) else { return nil }
        return image.jpegData(compressionQuality: 0.88)
        #endif
    }

    #if os(Android)
    // MARK: - Временные файлы

    private static func temporaryURL(name: String) -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-image", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(UUID().uuidString)-\(name)")
    }

    private static func temporary(_ data: Data, name: String) -> URL? {
        let url = temporaryURL(name: name)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
    #endif
}
