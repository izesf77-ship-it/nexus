//
//  MediaPickers.swift
//  NEXUS
//
//  Приведение того, что выбрал человек, к одному виду: файл в outbox плюс
//  метаданные, которые уедут в шифрованном конверте. Ни один пикер не отдаёт
//  наружу временный URL из Photos или Files — он живёт ровно до копирования.
//

import Foundation
import UIKit
import ImageIO
import SwiftUI
import PhotosUI
import AVFoundation
import UniformTypeIdentifiers
import CoreTransferable

enum MediaImport {
    static func reviewImage(_ url: URL) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1800
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: cg)
    }

    static func image(from data: Data, name: String) -> NXMediaDraft? {
        guard let image = UIImage(data: data) else { return nil }
        let resized = NXThumbnail.scaled(image, maxDimension: NXMediaLimits.imageMaxDimension)
        guard let jpeg = resized.jpegData(compressionQuality: 0.9) else { return nil }
        guard let url = try? MediaOutbox.write(jpeg, name: name) else { return nil }
        return NXMediaDraft(kind: .photo, name: name, mime: "image/jpeg", localURL: url,
                            width: Int(resized.size.width * resized.scale),
                            height: Int(resized.size.height * resized.scale),
                            thumbnail: NXThumbnail.jpeg(from: resized))
    }

    static func image(_ image: UIImage) -> NXMediaDraft? {
        guard let data = image.jpegData(compressionQuality: 0.9) else { return nil }
        return self.image(from: data, name: "Фото \(Self.stamp()).jpg")
    }

    /// Квадрат по центру. Общий для стикеров и для аватара в профиле:
    /// вписывание с полями здесь не годится, нужен именно кроп.
    static func square(_ image: UIImage, side target: CGFloat = 512,
                       opaque: Bool = true) -> UIImage? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let side = min(image.size.width, image.size.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: target, height: target), format: format)
        return renderer.image { context in
            if opaque {
                context.cgContext.setFillColor(UIColor.black.cgColor)
                context.cgContext.fill(CGRect(x: 0, y: 0, width: target, height: target))
            } else {
                context.cgContext.clear(CGRect(x: 0, y: 0, width: target, height: target))
            }
            let scale = target / side
            image.draw(in: CGRect(x: -(image.size.width - side) / 2 * scale,
                                  y: -(image.size.height - side) / 2 * scale,
                                  width: image.size.width * scale,
                                  height: image.size.height * scale))
        }
    }

    /// Стикер: квадрат 512×512 PNG с альфа-каналом. Прозрачный фон
    /// сохраняется и в файле, и в миниатюре; MLS-конверт и media-E2EE
    /// переносят PNG байт-в-байт, а получатель декодирует его как обычное
    /// изображение. JPEG для стикеров больше не используется, иначе альфа
    /// потерялась бы при перекодировании.
    static func sticker(_ image: UIImage) -> NXMediaDraft? {
        guard let square = square(image, opaque: false),
              let data = square.pngData() else {
            return nil
        }
        let name = "Стикер \(Self.stamp()).png"
        guard let url = try? MediaOutbox.write(data, name: name) else { return nil }
        return NXMediaDraft(kind: .sticker, name: name, mime: "image/png", localURL: url,
                            width: 512, height: 512,
                            thumbnail: NXThumbnail.png(from: square)
                                ?? NXThumbnail.jpeg(from: square))
    }

    static func video(from source: URL,
                      name: String,
                      kind: NXMediaKind = .video,
                      squareThumbnail: Bool = false,
                      copy: Bool = true) async -> NXMediaDraft? {
        let url: URL
        if copy {
            guard let copied = try? MediaOutbox.copy(from: source, name: name) else { return nil }
            url = copied
        } else {
            url = source
            MediaOutbox.protect(url)
        }
        let asset = AVURLAsset(url: url)
        let loadedDuration = try? await asset.load(.duration)
        let duration = loadedDuration?.seconds ?? 0
        var width: Int?
        var height: Int?
        if let tracks = try? await asset.loadTracks(withMediaType: .video),
           let track = tracks.first {
            if let natural = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let transformed = natural.applying(transform)
                width = Int(abs(transformed.width))
                height = Int(abs(transformed.height))
            }
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        var thumb: Data?
        if let (cgImage, _) = try? await generator.image(at: .zero) {
            let image = UIImage(cgImage: cgImage)
            thumb = NXThumbnail.jpeg(from: squareThumbnail ? NXThumbnail.square(image) : image)
        }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "video/quicktime"
        return NXMediaDraft(kind: kind, name: name, mime: mime, localURL: url,
                            width: width, height: height, duration: duration,
                            thumbnail: thumb)
    }

    /// Документ из Files. Байты копируются как есть: это файл, а не картинка,
    /// поэтому никакой перекодировки, обрезки и «нормализации» типа. Имя по
    /// умолчанию — оригинальное (с расширением), MIME определяется по типу
    /// файла, а не по догадке. Необязательные `name`/`mime` нужны пересылке:
    /// в кэше MediaStore файл лежит как `<media_id>.<ext>`, и оригинальное имя
    /// сохраняется только в самом вложении.
    static func document(from source: URL, name: String? = nil, mime: String? = nil) -> NXMediaDraft? {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let original = source.lastPathComponent
        let provided = name.flatMap { $0.isEmpty ? nil : $0 } ?? original
        // Только последний компонент: путь из пикера не должен попасть в имя
        // файла, который увидит получатель.
        var finalName = (provided as NSString).lastPathComponent
        if finalName.isEmpty { finalName = "Документ" }
        // Расширение — часть имени: без него получатель потеряет тип файла.
        if (finalName as NSString).pathExtension.isEmpty, !source.pathExtension.isEmpty {
            finalName += "." + source.pathExtension
        }

        guard (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else { return nil }
        guard let copied = copyDocument(from: source, name: finalName) else { return nil }
        let resolvedMime = mime.flatMap { $0.isEmpty ? nil : $0 } ?? mimeType(for: source)
        return NXMediaDraft(kind: .document, name: finalName, mime: resolvedMime, localURL: copied)
    }

    private static func copyDocument(from source: URL, name: String) -> URL? {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var copied: URL?
        coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { readURL in
            copied = try? MediaOutbox.copy(from: readURL, name: name)
        }
        // The imported copy may be a regular sandbox URL with no provider.
        if let copied { return copied }
        return try? MediaOutbox.copy(from: source, name: name)
    }

    /// MIME по содержимому файла, а не только по расширению: Files может
    /// отдать файл без расширения или с неверным, но UTType из resource values
    /// всё равно знает тип. Последний запасной вариант — octet-stream:
    /// выдавать документ за изображение нельзя ни при каких условиях.
    static func mimeType(for url: URL) -> String {
        if let values = try? url.resourceValues(forKeys: [.contentTypeKey]),
           let type = values.contentType,
           let mime = type.preferredMIMEType {
            return mime
        }
        if let type = UTType(filenameExtension: url.pathExtension),
           let mime = type.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter.string(from: Date())
    }
}

extension MediaOutbox {
    static func write(_ data: Data, name: String) throws -> URL {
        let url = self.url(for: name)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
    }
}

/// Photos hands a video over as a file in a temporary location that disappears
/// with the picker. Copy it before returning.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = try MediaOutbox.copy(from: received.file,
                                            name: received.file.lastPathComponent)
            return PickedMovie(url: copy)
        }
    }
}

/// Camera for a single photo or a regular video. Video notes have their own
/// recorder: they are square, front-facing and held, not a picker.
struct CameraPicker: UIViewControllerRepresentable {
    let onPicked: (UIImage?, URL?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.videoQuality = .typeHigh
        picker.videoMaximumDuration = 60
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let parent: CameraPicker

        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                parent.onPicked(image, nil)
            } else if let url = info[.mediaURL] as? URL {
                parent.onPicked(nil, url)
            } else {
                parent.onPicked(nil, nil)
            }
            picker.dismiss(animated: true)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.onPicked(nil, nil)
            picker.dismiss(animated: true)
        }
    }
}

/// Ask Files for materialized copies. In particular a file provider need not
/// grant our process a persistent security-scoped URL to its own document.
struct NXDocumentPicker: UIViewControllerRepresentable {
    let finish: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var callback: (([URL]) -> Void)?
        init(_ finish: @escaping ([URL]) -> Void) { callback = finish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            callback?(urls)
            callback = nil
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            callback?([])
            callback = nil
        }
    }
}

extension MediaImport {
    enum DocumentIssue: LocalizedError {
        case empty(String), size(String), cannotRead(String)
        var errorDescription: String? {
            switch self {
            case .empty(let name): return "Файл «\(name)» пуст."
            case .size(let name): return "Файл «\(name)» слишком большой. Лимит загрузки с учётом шифрования — 2 ГБ."
            case .cannotRead(let name): return "Не удалось открыть «\(name)». Проверьте доступ к файлу и свободное место."
            }
        }
    }

    static func documents(_ urls: [URL]) -> Result<NXAttachmentBatch, DocumentIssue> {
        var drafts: [NXMediaDraft] = []
        func fail(_ issue: DocumentIssue) -> Result<NXAttachmentBatch, DocumentIssue> {
            for item in drafts { MediaOutbox.remove(item.localURL.path) }
            return .failure(issue)
        }
        for source in urls {
            let name = source.lastPathComponent
            guard let item = document(from: source) else { return fail(.cannotRead(name)) }
            drafts.append(item)
            guard item.size > 0 else { return fail(.empty(name)) }
            guard item.size <= 2_147_483_648 - 13 - 32 * 2048 else { return fail(.size(name)) }
        }
        return .success(NXAttachmentBatch(drafts))
    }
}
