//
//  AndroidBridge.swift
//  NexusAndroid
//
//  Мост к платформенной части Android.
//
//  Swift в Fuse-режиме компилируется в нативный код: `import android.graphics`
//  там не существует, потому что это не модуль Swift, а пакет Java. Поэтому
//  всё, что требует android.*, живёт в Kotlin (`Android/app/src/main/kotlin/
//  MediaBridge.kt`), а здесь — тонкая обёртка через AnyDynamicObject.
//
//  Вызовы AnyDynamicObject не проверяются компилятором: имя метода и тип
//  результата знает только рантайм. Чтобы ошибка не разъехалась по экранам,
//  все они собраны в этом файле, по одному месту на операцию.
//

import Foundation
#if os(Android)
import SkipFuse
#endif

/// Событие из Kotlin: выбранное фото, документ, снимок камеры, кружок, ошибка.
struct AndroidMediaEvent {
    let kind: String
    let path: String?
    let duration: Double?
    let message: String?
    var selection: String?
}

enum AndroidBridge {
    #if os(Android)
    /// Skip ищет статические функции Kotlin в companion object.
    /// На стороне Android это один экземпляр на весь процесс.
    private static let media: AnyDynamicObject? =
        try? AnyDynamicObject(forStaticsOfClassName: "nexus.android.MediaBridge")
    #endif

    static func chatBackEnabled(_ enabled: Bool) {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.chatBackEnabled(enabled)
        #endif
    }

    static func copyRecovery(_ value: String) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let result: Bool? = try? media.copyRecovery(value)
        return result == true
        #else
        return false
        #endif
    }

    static func pushToken() -> String {
        #if os(Android)
        guard let media else { return "" }
        let value: String? = try? media.pushToken()
        return value ?? ""
        #else
        return "unconfigured"
        #endif
    }

    static func pushSettings() {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.pushSettings()
        #endif
    }

    static func pushRegistered(_ active: Bool) {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.pushRegistered(active)
        #endif
    }

    // MARK: - Картинки

    static func imageSize(_ path: String) -> (width: Int, height: Int)? {
        #if os(Android)
        guard let media else { return nil }
        let width: Int? = try? media.imageWidth(path)
        let height: Int? = try? media.imageHeight(path)
        guard let width, let height, width > 0, height > 0 else { return nil }
        return (width, height)
        #else
        return nil
        #endif
    }

    static func resizeJpeg(_ source: String, _ destination: String, maxDimension: Int, quality: Int) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.resizeJpeg(source, destination, maxDimension, quality)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func thumbnailJpeg(_ source: String, _ destination: String, maxDimension: Int, limit: Int) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.thumbnailJpeg(source, destination, maxDimension, limit)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func squareJpeg(_ source: String, _ destination: String, side: Int, quality: Int) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.squareJpeg(source, destination, side, quality)
        return ok ?? false
        #else
        return false
        #endif
    }

    /// Квадрат-стикер с сохранением альфа-канала (PNG).
    static func squarePng(_ source: String, _ destination: String, side: Int) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.squarePng(source, destination, side)
        return ok ?? false
        #else
        return false
        #endif
    }

    /// Прозрачная PNG-миниатюра в лимит MLS-конверта.
    static func thumbnailPng(_ source: String, _ destination: String,
                             maxDimension: Int, limit: Int) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.thumbnailPng(source, destination, maxDimension, limit)
        return ok ?? false
        #else
        return false
        #endif
    }

    // MARK: - Видео

    static func videoSize(_ path: String) -> (width: Int, height: Int, rotation: Int) {
        #if os(Android)
        guard let media else { return (0, 0, 0) }
        let width: Int? = try? media.videoWidth(path)
        let height: Int? = try? media.videoHeight(path)
        let rotation: Int? = try? media.videoRotation(path)
        return (width ?? 0, height ?? 0, rotation ?? 0)
        #else
        return (0, 0, 0)
        #endif
    }

    static func videoDuration(_ path: String) -> Double {
        #if os(Android)
        guard let media else { return 0 }
        let seconds: Double? = try? media.videoDuration(path)
        return seconds ?? 0
        #else
        return 0
        #endif
    }

    static func videoThumbnail(_ source: String, _ destination: String, maxDimension: Int, square: Bool) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.videoThumbnail(source, destination, maxDimension, square)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func openVideoPlayer(_ path: String, round: Bool) {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.openVideoPlayer(path, round)
        #endif
    }

    static func openVideoNoteRecorder(_ path: String) {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.openVideoNoteRecorder(path)
        #endif
    }

    /// Path to the native copy of the iOS LaunchMark brand asset, or nil if
    /// the resource is unavailable. SplashView decodes it via UIImage(data:).
    static func launchLogoPath() -> String? {
        #if os(Android)
        guard let media else { return nil }
        let path: String? = try? media.launchLogoPath()
        return path
        #else
        return nil
        #endif
    }

    // MARK: - Голос

    static func startVoice(_ path: String) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.startVoice(path)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func voiceAmplitude() -> Int {
        #if os(Android)
        guard let media else { return 0 }
        let value: Int? = try? media.voiceAmplitude()
        return value ?? 0
        #else
        return 0
        #endif
    }

    static func stopVoice() -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.stopVoice()
        return ok ?? false
        #else
        return false
        #endif
    }

    static func cancelVoice() {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.cancelVoice()
        #endif
    }

    static func startVoicePlayback(_ path: String) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.startVoicePlayback(path)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func pauseVoice(_ paused: Bool) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.pauseVoice(paused)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func setVoiceRate(_ rate: Double) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.setVoiceRate(Int64(rate * 100))
        return ok ?? false
        #else
        return false
        #endif
    }

    static func voicePosition() -> Double {
        #if os(Android)
        guard let media else { return 0 }
        let ms: Int64? = try? media.voicePositionMs()
        return Double(ms ?? 0) / 1000
        #else
        return 0
        #endif
    }

    static func voiceDuration() -> Double {
        #if os(Android)
        guard let media else { return 0 }
        let ms: Int64? = try? media.voiceDurationMs()
        return Double(ms ?? 0) / 1000
        #else
        return 0
        #endif
    }

    static func voiceIsPlaying() -> Bool {
        #if os(Android)
        guard let media else { return false }
        let playing: Bool? = try? media.voiceIsPlaying()
        return playing ?? false
        #else
        return false
        #endif
    }

    static func seekVoice(_ seconds: Double) {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.seekVoice(Int64(seconds * 1000))
        #endif
    }

    static func stopVoicePlayback() {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.stopVoicePlayback()
        #endif
    }

    // MARK: - Галерея

    static func reminder(_ id:String, at date:Date?) {
        #if os(Android)
        guard let media else { return }
        let epoch = String(Int64((date?.timeIntervalSince1970 ?? 0)*1000))
        let _:Bool? = try? media.localReminder(id,epoch)
        #endif
    }

    static func transcript(_ command: String, _ token: String, _ language: String, _ path: String = "") -> String {
        #if os(Android)
        guard let media, let result: String = try? media.localTranscript(command, token, language, path) else {
            return "unavailable"
        }
        return result
        #else
        return "unavailable"
        #endif
    }

    static func translate(_ token:String,_ source:String,_ from:String,_ to:String,completion:@escaping (String)->Void) {
        #if os(Android)
        guard let media, let started:Bool = try? media.localTranslation(token,source,from,to),started else {
            completion("")
            return
        }
        pollEvents(channel:"local-translation",kinds:[token],seconds:150) { events in
            completion(events.first?.message ?? "")
            return true
        }
        #else
        completion("")
        #endif
    }

    static func secureScreen(_ enabled:Bool) {
        #if os(Android)
        guard let media else { return }
        let _:Bool? = try? media.secureScreen(enabled)
        #endif
    }

    static func confirmScreenLock(completion: @escaping (String) -> Void) {
        #if os(Android)
        let request = "screen-lock-" + UUID().uuidString
        guard let media, let started: Bool = try? media.confirmScreenLock(request), started else {
            completion("unavailable")
            return
        }
        pollEvents(channel: "screen-lock", kinds: [request], seconds: 120) { events in
            completion(events.first?.message ?? "unavailable")
            return true
        }
        #else
        completion("unavailable")
        #endif
    }

    static func confirmRecovery(rotate: Bool, completion: @escaping (String) -> Void) {
        #if os(Android)
        let request = "recovery-" + UUID().uuidString
        guard let media, let started: Bool = try? media.confirmRecovery(request, rotate), started else {
            completion("unavailable")
            return
        }
        pollEvents(channel: "recovery", kinds: [request], seconds: 120) { events in
            completion(events.first?.message ?? "unavailable")
            return true
        }
        #else
        completion("unavailable")
        #endif
    }

    static func pickFeedVideo(_ request: String) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let started: Bool? = try? media.pickFeedVideo(request)
        return started == true
        #else
        return false
        #endif
    }

    static func pickFeedImages(_ request: String, maximum: Int, profile: Bool, crop: Bool) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let started: Bool? = try? media.pickFeedImages(request, maximum, profile, crop)
        return started == true
        #else
        return false
        #endif
    }

    static func pickImage() {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.pickImage()
        #endif
    }

    // MARK: - Файлы и камера

    static func pickAttachments(_ request: String, source: String) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let started: Bool? = try? media.pickAttachments(request, source)
        return started ?? false
        #else
        return false
        #endif
    }

    static func saveRecoveryDocument(_ document: String) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let started: Bool? = try? media.saveRecoveryDocument(document)
        return started == true
        #else
        return false
        #endif
    }

    static func cancelRecoveryDocument() {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.cancelRecoveryDocument()
        #endif
    }

    static func themeQR(_ link: String) -> Data? {
        #if os(Android)
        guard let media else { return nil }
        let value: String? = try? media.themeQR(link)
        guard let value, !value.isEmpty else { return nil }
        return Data(base64Encoded: value)
        #else
        return nil
        #endif
    }

    static func tapFeedback() { feedback("tap") }

    static func feedback(_ kind: String) {
        #if os(Android)
        guard UserDefaults.standard.object(forKey: "nexus.haptics") == nil ||
                UserDefaults.standard.bool(forKey: "nexus.haptics"), let media else { return }
        let _: Bool? = try? media.feedback(kind)
        #endif
    }

    static func shareFeedText(_ text: String) {
        #if os(Android)
        guard let media else { return }
        let _: Bool? = try? media.shareFeedText(text)
        #endif
    }

    static func shareTheme(_ json: String) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.shareTheme(json)
        return ok ?? false
        #else
        return false
        #endif
    }

    static func exportPhoto(_ path: String, save: Bool) -> String {
        #if os(Android)
        guard let media else { return "failed" }
        let result: String? = try? media.exportPhoto(path, save)
        return result ?? "failed"
        #else
        return "failed"
        #endif
    }

    static func openFile(_ path: String, mime: String, name: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            openDocument(path, mime: mime, name: name)
        }.value
    }

    private static func openDocument(_ path: String, mime: String, name: String) -> Bool {
        #if os(Android)
        guard let media else { return false }
        let ok: Bool? = try? media.openFile(path, mime, name)
        return ok ?? false
        #else
        return false
        #endif
    }

    /// Строка «0.3.2 (7)» из манифеста Android. На iOS Bundle.main не знает
    /// versionName, поэтому значение берётся у платформы.
    static func composeSupportEmail() -> Bool {
        #if os(Android)
        guard let media else { return false }
        let opened: Bool? = try? media.composeSupportEmail()
        return opened ?? false
        #else
        return false
        #endif
    }

    static func appVersion() -> String {
        #if os(Android)
        guard let media else { return "" }
        let value: String? = try? media.appVersion()
        return value ?? ""
        #else
        return ""
        #endif
    }

    // MARK: - События

    /// Забирает накопившиеся события. Пустой массив — ничего не произошло.
    static func drainEvents() -> [AndroidMediaEvent] {
        #if os(Android)
        guard let media else { return [] }
        let raw: String? = try? media.takeEvents()
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return [] }
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list.map { item in
            AndroidMediaEvent(
                kind: item["kind"] as? String ?? "",
                path: item["path"] as? String,
                duration: item["duration"] as? Double,
                message: item["message"] as? String,
                selection: item["selection"] as? String
            )
        }
        #else
        return []
        #endif
    }

    /// Registers a typed waiter for MediaBridge events. Events are no longer
    /// drained by whoever happens to poll first: an old picker/recorder cannot
    /// steal and discard a later document/videoNote result. `channel` replays
    /// the latest request for the same UI action, cancelling the previous one.
    /// The callback runs on MainActor.
    static func pollEvents(channel: String, kinds: Set<String>, seconds: Double,
                           handler: @escaping ([AndroidMediaEvent]) -> Bool) {
        #if os(Android)
        Task { @MainActor in
            AndroidMediaEventRouter.shared.register(channel: channel, kinds: kinds,
                                                    seconds: seconds, handler: handler)
        }
        #endif
    }
}
