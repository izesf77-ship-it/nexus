//
//  AndroidVideo.swift
//  NexusAndroid
//
//  Мост к двум платформенным экранам: запись кружка (CameraX) и просмотр
//  видео (TextureView + MediaPlayer). Оба живут в Kotlin-Activity, потому что
//  Skip Fuse не умеет встраивать Android-вид в иерархию SwiftUI.
//
//  Запуск и результат идут через `MediaBridge`: Swift называет путь и забирает
//  событие, а как именно открыть активность и вернуть файл, решает Kotlin.
//

import Foundation
import NexusCore

enum AndroidVideoNotes {
    /// Открывает круглую камеру. Файл пишется сразу в outbox, поэтому
    /// отмена — это удаление одного файла, а не уборка в галерее.
    static func record(onFinish: @escaping (URL, Double) -> Void,
                       onError: @escaping (String) -> Void) {
        #if os(Android)
        let file = AndroidMediaStore.shared.outboxURL(name: "video-note.mp4")
        AndroidBridge.openVideoNoteRecorder(file.path)
        // Пишем до 60 секунд, но человек может и передумать, и просто
        // задержаться на экране — двух минут хватает с запасом.
        AndroidBridge.pollEvents(seconds: 120) { events in
            if let note = events.first(where: { $0.kind == "videoNote" }), let path = note.path {
                onFinish(URL(fileURLWithPath: path), note.duration ?? 0)
                return true
            }
            if let failure = events.first(where: { $0.kind == "videoError" }) {
                onError(failure.message ?? "Запись не удалась")
                return true
            }
            return false
        }
        #else
        onError("Запись доступна только на устройстве")
        #endif
    }
}

enum AndroidVideoPlayer {
    /// Полноэкранный плеер. `round` включает овальную маску и зацикливание —
    /// это кружок; обычное видео получает скруглённые углы и таймлайн.
    static func open(url: URL, round: Bool) {
        #if os(Android)
        AndroidBridge.openVideoPlayer(url.path, round: round)
        #endif
    }
}

/// Метаданные ролика и квадратная миниатюра для MLS-конверта. Считаются на
/// устройстве один раз, до шифрования: получатель видит кружок сразу, ещё
/// когда сам файл качается.
enum NXVideoTools {
    struct Metadata {
        let width: Int
        let height: Int
        let duration: Double
        let thumbnail: Data?
    }

    static func metadata(for url: URL, square: Bool) -> Metadata? {
        #if os(Android)
        let (width, height, rotation) = AndroidBridge.videoSize(url.path)
        guard width > 0, height > 0 else { return nil }
        let duration = AndroidBridge.videoDuration(url.path)

        // Кадр вынимает Kotlin: MediaMetadataRetriever и поворот кадра — его
        // работа. Сюда приходит уже готовый JPEG, который надо только ужать
        // до размера конверта.
        var thumbnail: Data?
        let frame = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-frame-\(UUID().uuidString).jpg")
        if AndroidBridge.videoThumbnail(url.path, frame.path, maxDimension: 320, square: square),
           let jpeg = try? Data(contentsOf: frame) {
            thumbnail = NXImageTools.thumbnail(from: jpeg,
                                               maxDimension: 320,
                                               limit: NXMediaLimits.thumbnailBytes)
        }
        try? FileManager.default.removeItem(at: frame)

        // Для портретного ролика поворот меняет местами стороны: описание
        // должно совпадать с тем, что увидит получатель.
        let portrait = rotation == 90 || rotation == 270
        return Metadata(width: portrait ? height : width,
                        height: portrait ? width : height,
                        duration: duration,
                        thumbnail: thumbnail)
        #else
        return nil
        #endif
    }
}
