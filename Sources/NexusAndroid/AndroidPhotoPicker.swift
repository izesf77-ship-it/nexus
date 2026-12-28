//
//  AndroidPhotoPicker.swift
//  NexusAndroid
//
//  Системный выбор изображения. SkipUI не даёт PhotosPicker, поэтому галерею
//  открывает отдельная Kotlin-активность (`MediaPickActivity`) с контрактом
//  GetContent: разрешения на галерею не нужно, приложение получает только
//  выбранный файл.
//
//  Результат приходит не колбэком JVM, а событием в MediaBridge, которое
//  Swift забирает опросом. Иначе никак: активность возвращается в уже
//  запущенный процесс, а объекта Activity, к которому можно привязать
//  колбэк, у нативного Swift нет.
//

import Foundation
import NexusCore

enum AndroidPhotoPicker {
    static func pickFeedVideo(_ completion: @escaping (FeedVideoDraft?, String?) -> Void) {
        let request = "video-" + UUID().uuidString
        guard AndroidBridge.pickFeedVideo(request) else {
            completion(nil, "Не удалось открыть галерею")
            return
        }
        AndroidBridge.pollEvents(channel: request, kinds: [request], seconds: 600) { events in
            guard let event = events.first else { return false }
            guard let path = event.path, !path.isEmpty else {
                completion(nil, event.message)
                return true
            }
            do { completion(try FeedVideoDraft(temporaryFile: URL(fileURLWithPath: path)), nil) }
            catch { completion(nil, error.localizedDescription) }
            return true
        }
    }

    static func pickFeedImages(maximum: Int = 4, profile: Bool = false, crop: Bool = false, stickers: Bool = false, _ completion: @escaping ([Data], String?) -> Void) {
        let request = (stickers ? "stickers-" : "feed-") + UUID().uuidString
        guard AndroidBridge.pickFeedImages(request, maximum: maximum, profile: profile, crop: crop) else {
            completion([], "Не удалось открыть галерею")
            return
        }
        AndroidBridge.pollEvents(channel: request, kinds: [request], seconds: 600) { events in
            guard let event = events.first else { return false }
            let paths = (event.path ?? "").split(separator: "\n").map { String($0) }
            let failure = event.message
            Task {
                let photos = await Task.detached(priority: .userInitiated) {
                    paths.compactMap { path -> Data? in
                        let url = URL(fileURLWithPath: path)
                        defer { try? FileManager.default.removeItem(at: url) }
                        return try? Data(contentsOf: url)
                    }
                }.value
                await MainActor.run {
                    if photos.count == paths.count { completion(photos, failure) }
                    else { completion([], "Не удалось прочитать фото") }
                }
            }
            return true
        }
    }

    /// Открывает галерею и отдаёт байты выбранного изображения. Колбэк
    /// вызывается один раз; отмена не вызывает ничего.
    static func pickImage(onError: ((String) -> Void)? = nil, onPicked: @escaping (Data) -> Void) {
        #if os(Android)
        AndroidBridge.pickImage()
        AndroidBridge.pollEvents(channel: "gallery", kinds: ["picked", "galleryError"], seconds: 300) { events in
            if let failure = events.first(where: { $0.kind == "galleryError" }) {
                Task { @MainActor in onError?(failure.message ?? "Не удалось открыть галерею") }
                return true
            }
            guard let picked = events.first(where: { $0.kind == "picked" }), let path = picked.path else {
                return false
            }
            // Чтение файла — не на главном потоке: снимок с камеры бывает
            // на десяток мегабайт, а экран чата в этот момент уже виден.
            Task {
                let data = await Task.detached(priority: .userInitiated) {
                    try? Data(contentsOf: URL(fileURLWithPath: path))
                }.value
                try? FileManager.default.removeItem(atPath: path)
                guard let data else { return }
                await MainActor.run { onPicked(data) }
            }
            return true
        }
        #endif
    }
}
