//
//  AndroidVideo.swift
//  NexusAndroid
//
//  Мост к двум платформенным экранам: запись кружка (CameraX) и просмотр
//  видео (TextureView + MediaPlayer). Оба живут в Kotlin-Activity, потому что
//  Skip Fuse не умеет встраивать Android-вид в иерархию SwiftUI. Swift знает
//  только имя класса и extras — так же, как PhotosPicker ходит через
//  ActivityResultRegistry, не зная внутренностей галереи.
//

import Foundation
import SwiftUI
import NexusCore

#if os(Android)
import android.content.Intent
import android.media.MediaMetadataRetriever
import androidx.activity.result.ActivityResult
import androidx.activity.result.ActivityResultRegistry
import androidx.activity.result.contract.ActivityResultContracts
#endif

enum AndroidVideoNotes {
    /// Открывает круглую камеру. Файл пишется сразу в outbox, поэтому
    /// отмена — это удаление одного файла, а не уборка в галерее.
    static func record(onFinish: @escaping (URL, Double) -> Void,
                       onError: @escaping (String) -> Void) {
        #if os(Android)
        guard let activity = UIApplication.shared.androidActivity else {
            onError("Экран недоступен")
            return
        }
        let file = AndroidMediaStore.shared.outboxURL(name: "video-note.mp4")
        let key = "nexus.video.note.record.\(UUID().uuidString)"
        let registry: ActivityResultRegistry = activity.activityResultRegistry
        let contract = ActivityResultContracts.StartActivityForResult()
        let launcher = registry.register(key, contract) { (result: ActivityResult) in
            registry.unregister(key)
            guard result.resultCode == android.app.Activity.RESULT_OK,
                  let data = result.data else {
                if let data = result.data, let message = data.getStringExtra("error"), !message.isEmpty {
                    onError(message)
                }
                return
            }
            guard let path = data.getStringExtra("path"), !path.isEmpty else { return }
            let duration = data.getDoubleExtra("duration", 0)
            onFinish(URL(fileURLWithPath: path), duration)
        }
        let intent = Intent()
        intent.setClassName(activity, "nexus.android.VideoNoteRecordActivity")
        intent.putExtra("path", file.path)
        launcher.launch(intent)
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
        guard let activity = UIApplication.shared.androidActivity else { return }
        let intent = Intent()
        intent.setClassName(activity, "nexus.android.VideoNotePlayerActivity")
        intent.putExtra("path", url.path)
        intent.putExtra("round", round)
        activity.startActivity(intent)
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
        let retriever = MediaMetadataRetriever()
        defer { retriever.release() }
        do {
            try retriever.setDataSource(url.path)
        } catch {
            return nil
        }
        let width = Int(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH) ?? "") ?? 0
        let height = Int(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT) ?? "") ?? 0
        let rotation = Int(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION) ?? "") ?? 0
        let durationMs = Double(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION) ?? "") ?? 0
        guard width > 0, height > 0 else { return nil }

        var thumbnail: Data?
        if var frame = retriever.getFrameAtTime(0) {
            if rotation == 90 || rotation == 270 {
                frame = NXImageTools.rotated(frame, degrees: rotation)
            }
            let prepared = square
                ? NXImageTools.square(frame, side: 320)
                : NXImageTools.scaled(frame, maxDimension: 320)
            if let jpeg = NXImageTools.jpeg(prepared, quality: 82) {
                thumbnail = NXImageTools.thumbnail(from: jpeg,
                                                   maxDimension: 320,
                                                   limit: NXMediaLimits.thumbnailBytes)
            }
        }
        // Для портретного ролика поворот меняет местами стороны: описание
        // должно совпадать с тем, что увидит получатель.
        let portrait = rotation == 90 || rotation == 270
        return Metadata(width: portrait ? height : width,
                        height: portrait ? width : height,
                        duration: durationMs / 1000,
                        thumbnail: thumbnail)
        #else
        return nil
        #endif
    }
}
