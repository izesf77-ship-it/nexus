//
//  AndroidFilePicker.swift
//  NexusAndroid
//
//  Документы и съёмка камерой — два системных экрана, которых у SkipUI нет.
//  Оба открываются Kotlin-активностями (`DocumentPickActivity`,
//  `CameraCaptureActivity`), а результат приходит событием в MediaBridge.
//
//  Документ не читается в память: файл уже лежит в кэше приложения, поэтому
//  он переносится в outbox — там его ждёт шифрование. Для PDF на 40 МБ это
//  разница между «мгновенно» и «проглотили всю память».
//

import Foundation

enum AndroidFilePicker {
    struct PickedDocument {
        let url: URL
        let name: String
        let mime: String
    }

    /// Системный выбор файла. `onPicked` вызывается один раз; отмена молчит.
    static func pickDocument(onPicked: @escaping (PickedDocument) -> Void,
                             onError: @escaping (String) -> Void) {
        #if os(Android)
        AndroidBridge.pickDocument()
        AndroidBridge.pollEvents(channel: "document", kinds: ["document", "documentError"], seconds: 300) { events in
            if let failure = events.first(where: { $0.kind == "documentError" }) {
                let message = failure.message ?? "Не удалось открыть файл"
                Task { @MainActor in onError(message) }
                return true
            }
            guard let document = events.first(where: { $0.kind == "document" }),
                  let path = document.path else { return false }
            let name = document.name ?? "Файл"
            let mime = document.mime ?? "application/octet-stream"
            Task {
                let url = await Task.detached(priority: .userInitiated) { () -> URL? in
                    let source = URL(fileURLWithPath: path)
                    let destination = AndroidMediaStore.shared.outboxURL(name: name)
                    do {
                        try? FileManager.default.removeItem(at: destination)
                        try FileManager.default.moveItem(at: source, to: destination)
                        return destination
                    } catch {
                        return nil
                    }
                }.value
                await MainActor.run {
                    guard let url else {
                        onError("Не удалось прочитать файл")
                        return
                    }
                    onPicked(PickedDocument(url: url, name: name, mime: mime))
                }
            }
            return true
        }
        #endif
    }

    /// Съёмка камерой. Отдаёт байты JPEG: дальше их обрабатывает тот же
    /// конвейер, что и галерею, — перекодирование, миниатюра, NXMF.
    static func capturePhoto(onCaptured: @escaping (Data) -> Void,
                             onError: @escaping (String) -> Void) {
        #if os(Android)
        AndroidBridge.takePhoto()
        AndroidBridge.pollEvents(channel: "camera-photo", kinds: ["photo", "photoError"], seconds: 300) { events in
            if let failure = events.first(where: { $0.kind == "photoError" }) {
                let message = failure.message ?? "Камера недоступна"
                Task { @MainActor in onError(message) }
                return true
            }
            guard let shot = events.first(where: { $0.kind == "photo" }),
                  let path = shot.path else { return false }
            Task {
                let data = await Task.detached(priority: .userInitiated) {
                    try? Data(contentsOf: URL(fileURLWithPath: path))
                }.value
                try? FileManager.default.removeItem(atPath: path)
                await MainActor.run {
                    guard let data else {
                        onError("Снимок не сохранился")
                        return
                    }
                    onCaptured(data)
                }
            }
            return true
        }
        #endif
    }
}
