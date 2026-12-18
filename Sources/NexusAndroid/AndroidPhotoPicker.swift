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

enum AndroidPhotoPicker {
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
