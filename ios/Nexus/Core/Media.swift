//
//  Media.swift
//  NEXUS
//
//  Медиа как часть сообщения. Сервер видит только зашифрованный блоб и его
//  размер; имя файла, ключ, длительность и миниатюра едут внутри MLS-конверта.
//  Поэтому модель ниже — это то, что действительно остаётся на устройстве.
//

import Foundation
// `canImport`, not `#if !SKIP`: the shared target is compiled for Android
// without the SKIP flag, and asking the platform directly is what actually
// decides whether UIKit exists.
#if canImport(UIKit)
import UIKit
#endif

enum NXMediaKind: String, Codable, CaseIterable, Sendable {
    case photo
    case video
    case voice
    case videoNote = "video_note"
    case document
    case audio
    /// Стикер — это картинка с отдельной подачей: без пузыря, крупнее и без
    /// подписи. На сервере он едет как обычное изображение.
    case sticker

    /// Тип, который понимает сервер (`allowedKinds` в internal/mvp).
    var uploadKind: String {
        switch self {
        case .photo: return "image"
        case .video, .videoNote: return "video"
        case .voice: return "voice"
        case .audio: return "audio"
        case .sticker: return "image"
        case .document: return "document"
        }
    }

    /// Строка для списка чатов и уведомлений.
    var title: String {
        switch self {
        case .photo: return "Фото"
        case .video: return "Видео"
        case .voice: return "Голосовое сообщение"
        case .videoNote: return "Видеосообщение"
        case .document: return "Документ"
        case .audio: return "Аудио"
        case .sticker: return "Стикер"
        }
    }

    var symbol: String {
        switch self {
        case .photo: return "photo"
        case .video: return "video"
        case .voice: return "waveform"
        case .videoNote: return "video.circle"
        case .document: return "doc"
        case .audio: return "music.note"
        case .sticker: return "face.smiling"
        }
    }

    var isVisual: Bool { self == .photo || self == .video || self == .videoNote }
}

enum NXMediaError: LocalizedError {
    case missingFile
    case emptyFile
    case tooLarge
    case corrupt(String)
    case hashMismatch
    case cancelled

    var errorDescription: String? {
        switch self {
        case .missingFile: return "Файл больше недоступен на устройстве"
        case .emptyFile: return "Файл пустой"
        case .tooLarge: return "Файл слишком большой"
        case .corrupt(let detail): return "Не удалось прочитать файл: \(detail)"
        case .hashMismatch: return "Файл повреждён или подменён при передаче"
        case .cancelled: return "Загрузка отменена"
        }
    }
}

/// A media attachment as stored in a message. `attachmentId` is assigned by the
/// server after the encrypted blob is assembled; `key` and `noncePrefix` never
/// leave the MLS envelope. Local-only fields are used for the outbox and for
/// resuming an interrupted upload.
struct NXMedia: Codable, Equatable, Identifiable, Sendable {
    var mediaId: String
    var attachmentId: String?
    var kind: NXMediaKind
    var name: String
    var mime: String
    var size: Int64
    var key: Data
    var noncePrefix: Data
    var cipherSHA256: Data
    var width: Int?
    var height: Int?
    var duration: Double?
    var waveform: [Int]?
    var thumbnail: Data?
    var localPath: String?
    var cipherPath: String?
    var uploadId: String?

    var id: String { mediaId }
    var isUploaded: Bool { attachmentId != nil }
    #if canImport(UIKit)
    var thumbnailImage: UIImage? { thumbnail.flatMap(UIImage.init(data:)) }
    #endif

    /// Display aspect ratio, clamped so a panorama does not become a strip and
    /// a very tall screenshot does not fill the whole transcript.
    var aspectRatio: CGFloat {
        guard let width, let height, width > 0, height > 0 else { return 4.0 / 3.0 }
        return min(1.9, max(0.55, CGFloat(width) / CGFloat(height)))
    }

    // Never use a peer's raw identifier as a path. Distinguish files even
    // when the sender happens to reuse an identifier for different uploads.
    var cacheName: String? {
        guard !mediaId.isEmpty, mediaId.utf8.count <= 128,
              mediaId.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 95 }),
              cipherSHA256.count == 32 else { return nil }
        let digest = cipherSHA256.base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return mediaId + "-" + digest + "." + fileExtension
    }

    var fileExtension: String {
        let raw = (name as NSString).pathExtension.lowercased()
        let clean = raw.filter { $0.isLetter || $0.isNumber }
        if !clean.isEmpty { return String(clean.prefix(8)) }
        switch kind {
        case .photo: return "jpg"
        case .video, .videoNote: return "mov"
        case .voice: return "m4a"
        case .audio: return "mp3"
        case .sticker: return "jpg"
        case .document: return "bin"
        }
    }

    /// The API counts encrypted NXMF bytes. The message and the receiver
    /// need the original file length, including after a resumed upload.
    mutating func completeAttachment(id: String, storedBytes: Int64, storedDigest: String,
                                     encryptedBytes: Int64) throws {
        guard !id.isEmpty, size > 0, encryptedBytes > size,
              storedBytes == encryptedBytes, cipherSHA256.count == 32,
              Data(base64Encoded: storedDigest) == cipherSHA256 else {
            throw NXMediaError.hashMismatch
        }
        attachmentId = id
    }

    /// The descriptor that goes inside the encrypted payload. Local paths and
    /// the upload id are deliberately absent: the recipient does not need them
    /// and a leaked upload id would only help an attacker poll the server.
    var wire: NXMediaWire {
        NXMediaWire(id: mediaId, attachment: attachmentId, kind: kind, name: name,
                    mime: mime, size: size, key: key, nonce: noncePrefix,
                    sha256: cipherSHA256, width: width, height: height,
                    duration: duration, waveform: waveform, thumb: thumbnail)
    }

    init(mediaId: String, attachmentId: String? = nil, kind: NXMediaKind, name: String,
         mime: String, size: Int64, key: Data = Data(), noncePrefix: Data = Data(),
         cipherSHA256: Data = Data(), width: Int? = nil, height: Int? = nil,
         duration: Double? = nil, waveform: [Int]? = nil, thumbnail: Data? = nil,
         localPath: String? = nil, cipherPath: String? = nil, uploadId: String? = nil) {
        self.mediaId = mediaId
        self.attachmentId = attachmentId
        self.kind = kind
        self.name = name
        self.mime = mime
        self.size = size
        self.key = key
        self.noncePrefix = noncePrefix
        self.cipherSHA256 = cipherSHA256
        self.width = width
        self.height = height
        self.duration = duration
        self.waveform = waveform
        self.thumbnail = thumbnail
        self.localPath = localPath
        self.cipherPath = cipherPath
        self.uploadId = uploadId
    }

    /// A forward is a fresh upload. Only presentation metadata follows the file.
    func newForward(localFile: URL) -> NXMedia {
        NXMedia(mediaId: UUID().uuidString.lowercased(), kind: kind, name: name,
                mime: mime, size: size, width: width, height: height, duration: duration,
                waveform: waveform, thumbnail: thumbnail, localPath: localFile.path)
    }

    init(wire: NXMediaWire) {
        self.init(mediaId: wire.id, attachmentId: wire.attachment, kind: wire.kind,
                  name: wire.name, mime: wire.mime, size: wire.size,
                  key: wire.key, noncePrefix: wire.nonce, cipherSHA256: wire.sha256,
                  width: wire.width, height: wire.height, duration: wire.duration,
                  waveform: wire.waveform, thumbnail: wire.thumb)
    }
}

/// On-the-wire form. Data fields become base64 strings through JSONEncoder,
/// which is exactly the format the Go server stores without understanding it.
struct NXMediaWire: Codable, Equatable, Sendable {
    var id: String
    var attachment: String?
    var kind: NXMediaKind
    var name: String
    var mime: String
    var size: Int64
    var key: Data
    var nonce: Data
    var sha256: Data
    var width: Int?
    var height: Int?
    var duration: Double?
    var waveform: [Int]?
    var thumb: Data?
}

/// Version 2 of the MLS plaintext. Version 1 was a bare UTF-8 string; the
/// decoder keeps accepting it so old messages stay readable.
struct NXMessagePayload: Codable {
    var v: Int
    var text: String?
    var media: NXMediaWire?
    /// «Переслано от …». Лежит внутри шифротекста: сервер не должен знать,
    /// откуда пришло сообщение, даже если это просто подпись.
    var forwardedFrom: String?
    /// Была ли у источника галочка в момент пересылки. Тоже внутри
    /// шифротекста: сервер не должен знать, что сообщение переслано, а тем
    /// более — что его автор подтверждён. Старые конверты не содержат поле,
    /// поэтому оно опционально.
    var forwardedVerified: Bool?
    /// Набор стикера, из которого отправлена картинка. Необязательное поле:
    /// старые клиенты его не знают и продолжают показывать стикер как
    /// обычную картинку, а старые сообщения декодируются с nil. Лежит внутри
    /// MLS-конверта, как и остальные метаданные сообщения.
    var stickerPack: NXStickerPackRef?

    init(v: Int = 2, text: String?, media: NXMediaWire?,
         forwardedFrom: String? = nil, forwardedVerified: Bool? = nil,
         stickerPack: NXStickerPackRef? = nil) {
        self.v = v
        self.text = text
        self.media = media
        self.forwardedFrom = forwardedFrom
        self.forwardedVerified = forwardedVerified
        self.stickerPack = stickerPack
    }
}

/// A file chosen in the composer, before it has a key or an upload id. Lives in
/// the outbox directory until the message is sent or cancelled.
struct NXMediaDraft {
    var kind: NXMediaKind
    var name: String
    var mime: String
    var localURL: URL
    var width: Int?
    var height: Int?
    var duration: Double?
    var waveform: [Int]?
    var thumbnail: Data?

    var size: Int64 {
        let values = try? localURL.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }
}

enum NXMediaLimits {
    /// One upload chunk. Large enough to keep the request count low, small
    /// enough that a retry does not throw away much work.
    static let chunkSize = 4 << 20
    /// A thumbnail must fit inside one MLS envelope together with the rest of
    /// the descriptor: the server accepts 256 KiB of hex-encoded ciphertext.
    static let thumbnailBytes = 24 << 10
    static let imageMaxDimension: CGFloat = 4096
    static let videoNoteSeconds: Double = 60
}
