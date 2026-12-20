import Foundation
import NexusCore

enum AndroidFilePicker {
    enum Source: String { case gallery, documents, camera, theme }

    struct Item: Decodable {
        let path: String
        let kind: String
        let name: String
        let mime: String
        var url: URL { URL(fileURLWithPath: path) }
    }

    /// The theme editor still wants exactly one temporary document.
    static func pickDocument(onPicked: @escaping (Item) -> Void, onError: @escaping (String) -> Void) {
        pick(.theme, onPicked: { items in
            if let item = items.first { onPicked(item) }
        }, onError: onError)
    }

    static func pick(_ source: Source, onPicked: @escaping ([Item]) -> Void,
                     onError: @escaping (String) -> Void) {
        let request = "attachment-" + UUID().uuidString
        guard AndroidBridge.pickAttachments(request, source: source.rawValue) else {
            onError("Не удалось открыть выбор вложений")
            return
        }
        AndroidBridge.pollEvents(channel: request, kinds: [request], seconds: 1800) { events in
            guard let event = events.first else { return false }
            if let error = event.message {
                onError(error)
            } else if let selection = event.selection,
                      let items = try? JSONDecoder().decode([Item].self, from: Data(selection.utf8)) {
                if !items.isEmpty { onPicked(items) }
            } else {
                onError("Не удалось прочитать список вложений")
            }
            return true
        }
    }

    /// Only private cache copies arrive here. Build the batch in picker order,
    /// releasing each full resolution image before moving to the next one.
    static func prepare(_ items: [Item]) -> NXAttachmentBatch? {
        var drafts: [NXMediaDraft] = []
        defer { for item in items { try? FileManager.default.removeItem(at: item.url) } }
        guard !items.isEmpty else { return nil }
        for item in items {
            guard let draft = prepareOne(item) else {
                for draft in drafts { try? FileManager.default.removeItem(at: draft.localURL) }
                return nil
            }
            drafts.append(draft)
        }
        return NXAttachmentBatch(drafts)
    }

    private static func prepareOne(_ item: Item) -> NXMediaDraft? {
        let store = AndroidMediaStore.shared
        let name = item.kind == "photo" ? "Фото.jpg" : item.name
        let file = store.outboxURL(name: name)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: file) } }
        if item.kind == "photo" {
            guard AndroidBridge.resizeJpeg(item.path, file.path,
                    maxDimension: Int(NXMediaLimits.imageMaxDimension), quality: 90),
                  let size = AndroidBridge.imageSize(file.path) else { return nil }
            let thumb = store.outboxURL(name: "preview.jpg")
            defer { try? FileManager.default.removeItem(at: thumb) }
            let ok = AndroidBridge.thumbnailJpeg(file.path, thumb.path, maxDimension: 320,
                                                limit: NXMediaLimits.thumbnailBytes)
            let bytes = ok ? (try? Data(contentsOf: thumb)) : nil
            keep = true
            return NXMediaDraft(kind: .photo, name: name, mime: "image/jpeg", localURL: file,
                                width: size.width, height: size.height, duration: nil, waveform: nil, thumbnail: bytes)
        }
        do { try FileManager.default.moveItem(at: item.url, to: file) } catch { return nil }
        if item.kind == "video" {
            guard let meta = NXVideoTools.metadata(for: file, square: false) else { return nil }
            keep = true
            return NXMediaDraft(kind: .video, name: name, mime: item.mime, localURL: file,
                                width: meta.width, height: meta.height, duration: meta.duration,
                                waveform: nil, thumbnail: meta.thumbnail)
        }
        guard item.kind == "document",
              let draft = NXMediaDrafts.document(file: file, name: name, mime: item.mime),
              draft.size > 0 else { return nil }
        keep = true
        return draft
    }
}
