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
    /// Кружок короче полусекунды — случайный тап, а не сообщение.
    static let minimumDuration: Double = 0.5
    /// Поколение опроса: новый вызов record() вытесняет старый опрос, чтобы
    /// после отмены и повторного открытия камеры не оставались два ожидающих
    /// наблюдателя за одной очередью событий.
    private static var generation = 0

    /// Открывает круглую камеру. Файл пишется сразу в outbox, поэтому
    /// отмена — это удаление одного файла, а не уборка в галерее.
    ///
    /// Activity сообщает о результате через MediaBridge:
    /// * `videoNote` с путём файла и duration > 0 — запись подтверждена;
    /// * `videoNote` с тем же путём и duration = 0 — экран закрыли/отменили
    ///   без результата (опрос прекращается молча, ошибку не показываем);
    /// * `videoError` — реальная ошибка камеры/разрешений.
    ///
    /// События приходят в общую очередь, поэтому videoNote принимается только
    /// с тем же именем файла, которое выдал этот вызов: иначе запоздавшее
    /// событие прошлой сессии могло бы отправить старый/чужой файл.
    static func record(onFinish: @escaping (URL, Double) -> Void,
                       onError: @escaping (String) -> Void) {
        #if os(Android)
        let file = AndroidMediaStore.shared.outboxURL(name: "video-note.mp4")
        let expectedName = file.lastPathComponent
        generation += 1
        let token = generation
        AndroidBridge.openVideoNoteRecorder(file.path)
        // Пишем до 60 секунд, но человек может долго проверять предпросмотр —
        // пяти минут хватает с запасом. Отмена/отправка закрывают опрос сразу.
        AndroidBridge.pollEvents(channel: "video-note", kinds: ["videoNote", "videoError"], seconds: 300) { events in
            if generation != token { return true }
            if let note = events.first(where: { isExpectedVideoNote($0, name: expectedName) }),
               let path = note.path {
                let duration = note.duration ?? 0
                // duration = 0 — сигнал отмены этой же сессии (тот же путь):
                // файла нет, пузырь не создаём и ошибку не показываем.
                if duration <= 0 {
                    return true
                }
                let url = URL(fileURLWithPath: path)
                var size: Int64 = 0
                if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let number = attributes[.size] as? NSNumber {
                    size = number.int64Value
                }
                guard duration >= minimumDuration, size > 0 else {
                    try? FileManager.default.removeItem(at: url)
                    onError("Запись не получилась")
                    return true
                }
                onFinish(url, duration)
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

    #if os(Android)
    /// Событие videoNote принадлежит этому вызову, только если имя файла
    /// совпадает с выданным outbox-путём. Путь может отличаться префиксом
    /// каталога (symlink/нормализация), поэтому сравниваем последний компонент.
    private static func isExpectedVideoNote(_ event: AndroidMediaEvent, name: String) -> Bool {
        guard event.kind == "videoNote", let path = event.path, !path.isEmpty else { return false }
        return URL(fileURLWithPath: path).lastPathComponent == name
    }
    #endif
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
