//
//  VideoNoteRecorder.swift
//  NEXUS
//
//  Видеокружок: большой круглый предпросмотр камеры, удержание, фиксация,
//  отмена и обязательный предпросмотр записи перед отправкой. Файл пишется
//  сразу в outbox, поэтому отмена — это удаление одного файла, а не уборка в
//  галерее. Камера и микрофон останавливаются, пока показывается предпросмотр,
//  и освобождаются при уходе экрана, сворачивании и прерывании аудиосессии.
//
//  Автоотправки здесь нет: запись превращается в черновик (NXMediaDraft),
//  который композер отправляет только после явного подтверждения.
//

import Foundation
import AVFoundation
import SwiftUI
import UIKit

// Preview and movie output have independent connections. AVFoundation
// may replace either connection when changing inputs or resuming capture.
protocol NXVideoNoteMirrorConnection: AnyObject {
    var isVideoMirroringSupported: Bool { get }
    var automaticallyAdjustsVideoMirroring: Bool { get set }
    var isVideoMirrored: Bool { get set }
}

extension AVCaptureConnection: NXVideoNoteMirrorConnection {}

enum NXVideoNoteOrientation {
    static func configure(_ connection: NXVideoNoteMirrorConnection, selfiePreview: Bool) {
        guard connection.isVideoMirroringSupported else { return }
        if connection.automaticallyAdjustsVideoMirroring {
            connection.automaticallyAdjustsVideoMirroring = false
        }
        if connection.isVideoMirrored != selfiePreview { connection.isVideoMirrored = selfiePreview }
    }

    static func apply(to connection: AVCaptureConnection?, selfiePreview: Bool = false) {
        guard let connection else { return }
        if connection.isVideoOrientationSupported, connection.videoOrientation != .portrait {
            connection.videoOrientation = .portrait
        }
        configure(connection, selfiePreview: selfiePreview)
    }
}

// A camera input cannot be replaced reliably inside an AVCaptureMovieFileOutput
// recording. Keep takes local, join them in presentation order, and hand only
// the finished movie to the existing media outbox. Single takes bypass export.
enum RoundMovieJoin {
    static func render(_ urls: [URL], to destination: URL) async throws {
        let movie = AVMutableComposition()
        guard let video = movie.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = movie.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw NXMediaError.corrupt("нет дорожек") }

        let limit = CMTime(seconds: VideoNoteRecordingRules.maximumDuration, preferredTimescale: 600)
        var at = CMTime.zero
        var instructions: [AVMutableVideoCompositionInstruction] = []
        let canvas = CGSize(width: 720, height: 1280)
        for url in urls {
            try Task.checkCancellation()
            if at >= limit { break }
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let source = try await asset.loadTracks(withMediaType: .video).first,
                  let sound = try await asset.loadTracks(withMediaType: .audio).first
            else { throw NXMediaError.corrupt("не хватает видео или звука") }
            let (range, size, transform) = try await source.load(.timeRange, .naturalSize, .preferredTransform)
            let duration = CMTimeMinimum(range.duration, limit - at)
            let selected = CMTimeRange(start: range.start, duration: duration)
            let audible = CMTimeRangeGetIntersection(selected, otherRange: try await sound.load(.timeRange))
            guard duration.isNumeric, duration > .zero, audible.duration > .zero else {
                throw NXMediaError.corrupt("пустая часть видеосообщения")
            }
            try video.insertTimeRange(selected, of: source, at: at)
            try audio.insertTimeRange(audible, of: sound, at: at + (audible.start - selected.start))

            // Front and rear sensors can have opposite intrinsic rotations.
            // Apply each track's actual display matrix, never the selfie preview.
            let bounds = CGRect(origin: .zero, size: size).applying(transform)
            guard bounds.width > 0, bounds.height > 0 else { throw NXMediaError.corrupt("пустой кадр") }
            let scale = max(canvas.width / bounds.width, canvas.height / bounds.height)
            let matrix = transform.concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: canvas.width/2 - bounds.midX * scale,
                                                 y: canvas.height/2 - bounds.midY * scale))
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
            layer.setTransform(matrix, at: at)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: at, duration: duration)
            instruction.layerInstructions = [layer]
            instructions.append(instruction)
            at = at + duration
        }

        let composition = AVMutableVideoComposition()
        composition.renderSize = canvas
        composition.frameDuration = CMTime(value: 1, timescale: 30)
        composition.instructions = instructions
        guard at > .zero, let export = AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetHighestQuality)
        else { throw NXMediaError.corrupt("не удалось собрать видеосообщение") }
        export.outputURL = destination
        export.outputFileType = .mov
        export.videoComposition = composition
        export.timeRange = CMTimeRange(start: .zero, duration: at)
        try Task.checkCancellation()
        await withTaskCancellationHandler(operation: {
            await export.export()
        }, onCancel: { export.cancelExport() })
        try Task.checkCancellation()
        guard export.status == .completed else {
            throw export.error ?? NXMediaError.corrupt("не удалось сохранить видеосообщение")
        }
    }
}

@MainActor
final class VideoNoteRecorder: NSObject, ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var paused = false
    @Published private(set) var switching = false
    private var pieces: [URL] = []
    private var baseDuration: TimeInterval = 0
    private var joinTask: Task<Void, Error>?
    private var waitingForResume: Bool { paused && fileURL == nil && !pieces.isEmpty }

    var canFlip: Bool {
        guard isReady, !switching, !isProcessing, draft == nil, !tearingDown else { return false }
        return !isRecording || waitingForResume ||
            (timer != nil && elapsed - baseDuration >= 0.5 &&
             elapsed < VideoNoteRecordingRules.maximumDuration - 0.5)
    }

    private func clearPieces() {
        for url in pieces { RecordingFileCleanup.discard(url) }
        pieces.removeAll()
        baseDuration = 0
        switching = false
    }
    @Published private(set) var torch = false
    var hasTorch: Bool { videoInput?.device.hasTorch == true }
    private var pausedAt: Date?

    @available(iOS 18.0, *)
    func togglePause() {
        guard isRecording, !switching else { return }
        if waitingForResume {
            pausedAt = nil
            paused = false
            beginPiece()
            return
        }
        guard timer != nil else { return }
        let output = self.output
        if let since = pausedAt {
            startedAt = startedAt?.addingTimeInterval(Date().timeIntervalSince(since))
            pausedAt = nil
            paused = false
            sessionQueue.async { if output.isRecordingPaused { output.resumeRecording() } }
        } else {
            pausedAt = Date()
            paused = true
            sessionQueue.async { if output.isRecording { output.pauseRecording() } }
        }
    }

    func setTorch(_ value: Bool) {
        guard let device = videoInput?.device, device.hasTorch else { return }
        torch = value
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.torchMode = value ? .on : .off
            } catch {
                Task { @MainActor in self.torch = false }
            }
        }
    }
    @Published private(set) var isProcessing = false
    @Published private(set) var isReady = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var isFrontCamera = true
    /// Готовый черновик для предпросмотра. Пока он не подтверждён, файл
    /// принадлежит рекордеру и удаляется при отмене/уходе экрана.
    @Published private(set) var draft: NXMediaDraft?
    /// Ошибка требует настройки: показываем кнопку «Открыть Настройки».
    @Published private(set) var needsSettings = false
    /// Фатальная ошибка экрана (камера недоступна, запись не удалась).
    @Published var error: String?
    /// Короткое сообщение, не требующее закрывать экран («Слишком коротко»,
    /// «Не удалось переключить камеру»).
    @Published var notice: String?

    let session = AVCaptureSession()

    private let output = AVCaptureMovieFileOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var timer: Timer?
    private var startedAt: Date?
    private var fileURL: URL?
    private var cancelled = false
    private var stopGate = VideoNoteStopGate()
    private var watchdog: Task<Void, Never>?
    private var configured = false
    private var tearingDown = false
    private var draftHandedOff = false
    private var foreground = true
    private var suspendedByInterruption = false
    private var observers: [NSObjectProtocol] = []
    private let sessionQueue = DispatchQueue(label: "nexus.video-note.session", qos: .userInitiated)
    /// Поколение запуска/остановки сессии: stopSession() увеличивает его,
    /// поэтому запоздавший startRunning() не сделает isReady=true после ухода.
    private var sessionGeneration = 0

    // MARK: - Подготовка

    func prepare() async -> Bool {
        error = nil
        needsSettings = false
        guard !tearingDown else { return false }
        foreground = UIApplication.shared.applicationState != .background
        let cameraOK = await Self.permission(for: .video)
        let micOK = await Self.permission(for: .audio)
        // Экран мог закрыться, пока висел системный запрос разрешения.
        guard !tearingDown else { return false }
        guard cameraOK, micOK else {
            needsSettings = true
            error = "Нужны камера и микрофон. Разрешите доступ в Настройках."
            return false
        }
        // Пока висел системный запрос разрешения, приложение могли свернуть:
        // не поднимаем камеру в фоне, а показываем ошибку с «Повторить».
        guard UIApplication.shared.applicationState != .background else {
            foreground = false
            error = "Приложение ушло в фон"
            return false
        }
        let generation = sessionGeneration
        if !configured { await configureSession() }
        guard configured, generation == sessionGeneration, !tearingDown else { return false }
        suspendedByInterruption = false
        observe()
        await startSessionIfNeeded()
        guard !tearingDown else { return false }
        if !isReady, error == nil {
            error = "Камера не запустилась"
            return false
        }
        return isReady
    }

    /// Configures the capture session on the session queue. Doing this on the
    /// main thread can block for seconds when the camera is busy (for example
    /// while a call or another camera app owns it), which looked like a frozen
    /// recorder. The @MainActor state is updated only after the queue returns.
    private func configureSession() async {
        guard !configured else { return }
        let session = self.session
        let output = self.output
        let result: Result<(AVCaptureDeviceInput, AVCaptureDeviceInput), Error> =
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<(AVCaptureDeviceInput, AVCaptureDeviceInput), Error>, Never>) in
                sessionQueue.async {
                    var addedVideo: AVCaptureDeviceInput?
                    var addedAudio: AVCaptureDeviceInput?
                    session.beginConfiguration()
                    if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
                    do {
                        guard let videoDevice = AVCaptureDevice.default(.builtInWideAngleCamera,
                                                                        for: .video,
                                                                        position: .front) else {
                            throw NXMediaError.corrupt("камера не найдена")
                        }
                        let video = try AVCaptureDeviceInput(device: videoDevice)
                        guard session.canAddInput(video) else {
                            throw NXMediaError.corrupt("камера занята")
                        }
                        session.addInput(video)
                        addedVideo = video
                        guard let audioDevice = AVCaptureDevice.default(for: .audio) else {
                            throw NXMediaError.corrupt("микрофон не найден")
                        }
                        let audio = try AVCaptureDeviceInput(device: audioDevice)
                        guard session.canAddInput(audio) else {
                            throw NXMediaError.corrupt("микрофон занят")
                        }
                        session.addInput(audio)
                        addedAudio = audio
                        guard session.canAddOutput(output) else {
                            throw NXMediaError.corrupt("камера занята")
                        }
                        session.addOutput(output)
                        output.maxRecordedDuration = CMTime(seconds: VideoNoteRecordingRules.maximumDuration,
                                                            preferredTimescale: 600)
                        NXVideoNoteOrientation.apply(to: output.connection(with: .video))
                        session.commitConfiguration()
                        continuation.resume(returning: .success((video, audio)))
                    } catch {
                        if let addedVideo { session.removeInput(addedVideo) }
                        if let addedAudio { session.removeInput(addedAudio) }
                        session.commitConfiguration()
                        continuation.resume(returning: .failure(error))
                    }
                }
            }
        switch result {
        case .success(let inputs):
            videoInput = inputs.0
            audioInput = inputs.1
            configured = true
        case .failure(let failure):
            videoInput = nil
            audioInput = nil
            configured = false
            error = "Камера недоступна: \(failure.localizedDescription)"
        }
    }

    private func startSessionIfNeeded() async {
        guard configured, foreground, !tearingDown, draft == nil,
              !isRecording, !isProcessing, error == nil, !suspendedByInterruption else { return }
        sessionGeneration += 1
        let generation = sessionGeneration
        let session = self.session
        let started: Bool = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            sessionQueue.async {
                if !session.isRunning { session.startRunning() }
                continuation.resume(returning: session.isRunning)
            }
        }
        guard generation == sessionGeneration, foreground, !tearingDown else { return }
        isReady = started
    }

    private func stopSession() {
        if torch { setTorch(false) }
        sessionGeneration += 1
        isReady = false
        let session = self.session
        sessionQueue.async {
            if session.isRunning { session.stopRunning() }
        }
    }

    private func restartCameraIfAllowed() {
        guard foreground, !tearingDown, !suspendedByInterruption,
              configured, error == nil, draft == nil,
              !isRecording, !isProcessing else { return }
        Task { await startSessionIfNeeded() }
    }

    // MARK: - Запись

    func startRecording() {
        guard !isRecording, !isProcessing, isReady, configured,
              error == nil, draft == nil, videoInput != nil, fileURL == nil else { return }
        clearPieces()
        cancelled = false
        notice = nil
        elapsed = 0
        pausedAt = nil
        paused = false
        isRecording = true
        beginPiece()
        Haptics.tap()
    }

    private func beginPiece() {
        let url = MediaOutbox.url(for: "video-note.mov")
        fileURL = url
        startedAt = nil
        stopGate = VideoNoteStopGate()
        watch(url, starting: true)
        let output = self.output
        let remaining = max(0.1, VideoNoteRecordingRules.maximumDuration - baseDuration)
        sessionQueue.async {
            output.maxRecordedDuration = CMTime(seconds: remaining, preferredTimescale: 600)
            NXVideoNoteOrientation.apply(to: output.connection(with: .video))
            output.startRecording(to: url, recordingDelegate: self)
        }
    }

    // A quick release can precede didStart. Keep the stop request until
    // AVFoundation acknowledges the start, even for a cancelled take.
    private func didStart(_ url: URL) {
        guard matches(fileURL, url) else { return }
        if stopGate.didStart() {
            stopOutput()
        } else if isRecording {
            watchdog?.cancel()
            startedAt = Date()
            startTimer()
        }
    }

    private func watch(_ url: URL, starting: Bool) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard let self, self.matches(self.fileURL, url) else { return }
            self.fileURL = nil
            self.clearPieces()
            self.isRecording = false
            self.isProcessing = false
            self.stopTimer()
            self.stopOutput()
            self.stopSession()
            self.error = starting ? "Запись не началась" : "Не удалось завершить запись"
            RecordingFileCleanup.discard(url)
        }
    }

    private func stopOutput() {
        let output = self.output
        sessionQueue.async {
            if output.isRecording { output.stopRecording() }
        }
    }

    private func requestStop(_ url: URL) {
        watch(url, starting: false)
        if stopGate.requestStop() { stopOutput() }
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        isProcessing = true
        stopTimer()
        // The outstanding finish callback or camera change owns completion.
        // Never start a new piece after the finger has been lifted.
        if switching { return }
        if let fileURL { requestStop(fileURL) }
        else { Task { await completePieces() } }
    }

    func cancel() {
        if isRecording || isProcessing {
            cancelled = true
            joinTask?.cancel()
            stop()
            return
        }
        discardPreview(restartCamera: false)
    }

    func failPreparationIfStillNotReady() {
        guard !isReady, draft == nil, !isRecording, !isProcessing else { return }
        sessionGeneration += 1
        error = "Камера не запустилась. Проверьте, что её не занимает другое приложение, и повторите."
        isReady = false
    }

    /// «Переснять» на экране предпросмотра: удалить черновик и вернуть камеру.
    func retake() {
        discardPreview(restartCamera: true)
    }

    /// Подтверждение отправки: черновик переходит композеру, рекордер больше
    /// не удаляет его файл. Сам draft остаётся опубликованным до ухода экрана,
    /// чтобы предпросмотр не мигал камерой во время dismiss-анимации.
    func takeDraft() -> NXMediaDraft? {
        guard let draft, !draftHandedOff else { return nil }
        draftHandedOff = true
        notice = nil
        return draft
    }

    private func discardPreview(restartCamera: Bool) {
        if let draft, !draftHandedOff {
            RecordingFileCleanup.discard(draft.localURL)
        }
        draft = nil
        draftHandedOff = false
        elapsed = 0
        startedAt = nil
        notice = nil
        if restartCamera {
            restartCameraIfAllowed()
        }
    }

    func flip() {
        guard canFlip, configured, error == nil, videoInput != nil else { return }
        switching = true
        if torch { setTorch(false) }
        if isRecording, let fileURL {
            // Keep the hold and lock active while AVFoundation seals this file.
            stopTimer()
            requestStop(fileURL)
        } else {
            Task { await replaceCamera() }
        }
    }

    private func replaceCamera() async {
        guard !tearingDown, let previous = videoInput else { clearPieces(); return }
        let next: AVCaptureDevice.Position = isFrontCamera ? .back : .front
        let output = self.output
        isReady = false
        let session = self.session
        let generation = sessionGeneration
        let chosen: AVCaptureDeviceInput? = await withCheckedContinuation { continuation in
            sessionQueue.async {
                let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: next)
                let candidate = device.flatMap { try? AVCaptureDeviceInput(device: $0) }
                session.beginConfiguration()
                session.removeInput(previous)
                let selected: AVCaptureDeviceInput?
                if let candidate, session.canAddInput(candidate) {
                    session.addInput(candidate)
                    selected = candidate
                } else if session.canAddInput(previous) {
                    session.addInput(previous)
                    selected = previous
                } else {
                    selected = nil
                }
                NXVideoNoteOrientation.apply(to: output.connection(with: .video))
                session.commitConfiguration()
                continuation.resume(returning: selected)
            }
        }
        switching = false
        videoInput = chosen
        if let chosen { isFrontCamera = chosen.device.position == .front }
        guard !tearingDown, !cancelled, foreground, generation == sessionGeneration,
              !suspendedByInterruption else {
            clearPieces()
            if !tearingDown { resetAfterCancelled() }
            return
        }
        isReady = chosen != nil
        if chosen === previous { notice = "Не удалось переключить камеру" }
        else if chosen != nil { Haptics.tap() }
        if chosen == nil {
            if pieces.isEmpty { error = "Камера недоступна" }
            else { await completePieces() }
        } else if isRecording {
            if !paused { beginPiece() }
        } else if !pieces.isEmpty {
            await completePieces()
        }
    }

    private func startTimer() {
        stopTimer()
        // .common нужен, чтобы таймер шёл во время удержания пальца.
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard isRecording, !paused, let startedAt else { return }
        elapsed = VideoNoteRecordingRules.clamp(baseDuration + Date().timeIntervalSince(startedAt))
        if elapsed >= VideoNoteRecordingRules.maximumDuration {
            stop()
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Завершение файла

    private func matches(_ expected: URL?, _ actual: URL) -> Bool {
        guard let expected else { return false }
        return expected.standardizedFileURL.path == actual.standardizedFileURL.path
    }

    private func resetAfterCancelled() {
        clearPieces()
        isRecording = false
        isProcessing = false
        stopTimer()
        cancelled = false
        fileURL = nil
        elapsed = 0
        startedAt = nil
        restartCameraIfAllowed()
    }

    private func finishRecording(at outputFileURL: URL, error: Error?) async {
        guard matches(fileURL, outputFileURL) else {
            RecordingFileCleanup.discard(outputFileURL)
            return
        }
        watchdog?.cancel()
        stopTimer()
        let failed = (error as NSError?).map {
            ($0.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) != true
        } ?? false
        let duration = !failed && RecordingFileCleanup.size(of: outputFileURL) > 0
            ? (try? await AVURLAsset(url: outputFileURL).load(.duration))?.seconds : nil
        guard matches(fileURL, outputFileURL), !cancelled, !tearingDown else {
            RecordingFileCleanup.discard(outputFileURL)
            if !tearingDown { resetAfterCancelled() }
            return
        }
        fileURL = nil
        startedAt = nil
        if let duration, duration.isFinite, duration > 0 {
            MediaOutbox.protect(outputFileURL)
            pieces.append(outputFileURL)
            baseDuration += duration
            elapsed = VideoNoteRecordingRules.clamp(baseDuration)
        } else {
            // A release immediately after a flip may leave an empty tail.
            RecordingFileCleanup.discard(outputFileURL)
            if pieces.isEmpty {
                resetAfterCancelled()
                if failed { self.error = "Запись не удалась" }
                else { notice = "Видео не сохранилось" }
                return
            }
            notice = "Последняя часть не записалась"
        }
        if switching && isRecording && baseDuration < VideoNoteRecordingRules.maximumDuration - 0.5 {
            await replaceCamera()
            return
        }
        await completePieces()
    }

    private func completePieces() async {
        guard !tearingDown, !cancelled, let first = pieces.first else {
            if !tearingDown { resetAfterCancelled() }
            return
        }
        switching = false
        isRecording = false
        isProcessing = true
        stopTimer()
        let parts = pieces
        pieces.removeAll()
        baseDuration = 0
        let outputFileURL: URL
        if parts.count == 1 {
            outputFileURL = first
        } else {
            stopSession()
            let destination = MediaOutbox.url(for: "video-note.mov")
            let worker = Task { try await RoundMovieJoin.render(parts, to: destination) }
            joinTask = worker
            let timeout = Task {
                do { try await Task.sleep(nanoseconds: 90_000_000_000) } catch { return }
                worker.cancel()
            }
            let result = await worker.result
            timeout.cancel()
            joinTask = nil
            for part in parts { RecordingFileCleanup.discard(part) }
            guard !tearingDown, !cancelled else {
                RecordingFileCleanup.discard(destination)
                if !tearingDown { resetAfterCancelled() }
                return
            }
            guard case .success = result else {
                RecordingFileCleanup.discard(destination)
                isProcessing = false
                error = "Не удалось собрать видеосообщение"
                return
            }
            MediaOutbox.protect(destination)
            outputFileURL = destination
        }

        // Bound metadata/thumbnail loading too. Ignore a late result after retry.
        fileURL = outputFileURL
        watch(outputFileURL, starting: false)
        let result = await MediaImport.video(from: outputFileURL,
                                                      name: "Видеосообщение.mov",
                                                      kind: .videoNote,
                                                      squareThumbnail: true,
                                                      copy: false)
        guard matches(fileURL, outputFileURL) else { return }
        watchdog?.cancel()
        fileURL = nil
        guard let prepared = result else {
            RecordingFileCleanup.discard(outputFileURL)
            isProcessing = false
            elapsed = 0
            self.error = "Не удалось подготовить видео"
            return
        }

        // Пока считалась длительность/миниатюра, экран могли закрыть или
        // нажать «отмену». Тогда файл уже никому не нужен.
        guard !tearingDown, !cancelled else {
            RecordingFileCleanup.discard(prepared.localURL)
            isProcessing = false
            elapsed = 0
            cancelled = false
            return
        }

        switch VideoNoteRecordingRules.validate(duration: prepared.duration ?? 0,
                                                fileSize: RecordingFileCleanup.size(of: prepared.localURL)) {
        case .ready:
            elapsed = VideoNoteRecordingRules.clamp(prepared.duration ?? 0)
            draft = prepared
            draftHandedOff = false
            isProcessing = false
            notice = nil
            // Предпросмотр идёт без живой камеры: освобождаем её и микрофон.
            stopSession()
        case .tooShort:
            RecordingFileCleanup.discard(prepared.localURL)
            isProcessing = false
            elapsed = 0
            notice = "Слишком коротко — удерживайте дольше"
            restartCameraIfAllowed()
        case .emptyFile:
            RecordingFileCleanup.discard(prepared.localURL)
            isProcessing = false
            elapsed = 0
            notice = "Видео не сохранилось"
            restartCameraIfAllowed()
        }
    }

    // MARK: - Наблюдатели

    private func observe() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleBackground() }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleForeground() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleAudioInterruption(note) }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                                            object: session, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.handleCaptureInterrupted() }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
                                            object: session, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.handleCaptureResumed() }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                            object: session, queue: nil) { [weak self] note in
            Task { @MainActor in self?.handleRuntimeError(note) }
        })
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        for observer in observers { center.removeObserver(observer) }
        observers.removeAll()
    }

    private func handleBackground() {
        guard !tearingDown else { return }
        foreground = false
        if isRecording {
            abortActiveRecording(notice: "Запись остановлена: приложение ушло в фон")
        }
        stopSession()
    }

    private func handleForeground() {
        guard !tearingDown else { return }
        foreground = true
        guard configured, error == nil, draft == nil,
              !isRecording, !isProcessing, !suspendedByInterruption else { return }
        Task { await startSessionIfNeeded() }
    }

    private func handleAudioInterruption(_ note: Notification) {
        let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
            .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
        switch type {
        case .began:
            suspendedByInterruption = true
            if isRecording {
                abortActiveRecording(notice: "Запись прервана")
            }
            stopSession()
        case .ended:
            suspendedByInterruption = false
            restartCameraIfAllowed()
        default:
            break
        }
    }

    private func handleCaptureInterrupted() {
        suspendedByInterruption = true
        isReady = false
        if isRecording {
            abortActiveRecording(notice: "Запись прервана")
        }
    }

    private func handleCaptureResumed() {
        suspendedByInterruption = false
        restartCameraIfAllowed()
    }

    private func handleRuntimeError(_ note: Notification) {
        if isRecording || isProcessing { cancel() }
        stopSession()
        error = "Камера недоступна"
    }

    private func abortActiveRecording(notice text: String) {
        notice = text
        cancel()
    }

    // MARK: - Уборка

    /// Вызывается при исчезновении экрана. Отменяет активную запись, удаляет
    /// неподтверждённый черновик, снимает наблюдателей и останавливает камеру.
    /// Подтверждённый (переданный композеру) черновик не трогаем.
    func teardown() {
        tearingDown = true
        joinTask?.cancel()
        clearPieces()
        removeObservers()
        stopTimer()
        watchdog?.cancel()
        cancelled = true
        isRecording = false
        isProcessing = false
        stopOutput()
        if let draft, !draftHandedOff {
            RecordingFileCleanup.discard(draft.localURL)
        }
        draft = nil
        if let fileURL {
            RecordingFileCleanup.discard(fileURL)
            self.fileURL = nil
        }
        stopSession()
    }

    private static func permission(for media: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: media) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: media) { granted in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }
}

extension VideoNoteRecorder: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(_ output: AVCaptureFileOutput,
                                didStartRecordingTo fileURL: URL,
                                from connections: [AVCaptureConnection]) {
        Task { @MainActor in self.didStart(fileURL) }
    }

    nonisolated func fileOutput(_ output: AVCaptureFileOutput,
                                didFinishRecordingTo outputFileURL: URL,
                                from connections: [AVCaptureConnection],
                                error: Error?) {
        Task { @MainActor in
            await self.finishRecording(at: outputFileURL, error: error)
        }
    }
}

/// Живой предпросмотр камеры. Круглую маску и обрезку делает SwiftUI.
struct VideoNotePreview: UIViewRepresentable {
    let session: AVCaptureSession
    // Revisit the connection after configuration and camera switches, even
    // when SwiftUI keeps the same preview layer mounted.
    let camera: AVCaptureDevice.Position?

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        guard camera != nil else { return }
        NXVideoNoteOrientation.apply(to: uiView.videoPreviewLayer.connection, selfiePreview: camera == .front)
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}

/// Зацикленный предпросмотр уже записанного кружка. Без контролов плеера:
/// решение «Отправить / Переснять» принимает экран, а не системное меню.
struct VideoNoteLoopPreview: UIViewRepresentable {
    let url: URL
    let muted: Bool
    let seek: Double?
    @Binding var position: Double

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspectFill

        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .none
        player.isMuted = muted
        let progress = $position
        context.coordinator.timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.08, preferredTimescale: 600), queue: .main
        ) { time in
            if time.seconds.isFinite { progress.wrappedValue = time.seconds }
        }
        view.playerLayer.player = player
        context.coordinator.player = player

        let center = NotificationCenter.default
        context.coordinator.observers.append(
            center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak player] _ in
                player?.seek(to: .zero)
                player?.play()
            }
        )
        // Приложение умеет играть звук в фоне (звонки), поэтому предпросмотр
        // обязан замолчать при сворачивании, а не озвучивать чат из кармана.
        context.coordinator.observers.append(
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak player] _ in
                player?.pause()
            }
        )
        context.coordinator.observers.append(
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak player] _ in
                player?.play()
            }
        )
        player.play()
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
        guard let player = context.coordinator.player else { return }
        player.isMuted = muted
        if let seek, seek != context.coordinator.lastSeek {
            player.seek(to: CMTime(seconds: seek, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
        }
        context.coordinator.lastSeek = seek
    }

    static func dismantleUIView(_ uiView: PlayerView, coordinator: Coordinator) {
        if let token = coordinator.timeObserver {
            coordinator.player?.removeTimeObserver(token)
            coordinator.timeObserver = nil
        }
        coordinator.player?.pause()
        coordinator.player = nil
        uiView.playerLayer.player = nil
        let center = NotificationCenter.default
        for observer in coordinator.observers { center.removeObserver(observer) }
        coordinator.observers.removeAll()
    }

    final class Coordinator {
        var lastSeek: Double?
        var timeObserver: Any?
        var player: AVPlayer?
        var observers: [NSObjectProtocol] = []
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer {
            layer as! AVPlayerLayer
        }
    }
}

enum NXRoundPress: Equatable {
    case idle, holding, cancelArmed, locked, released, cancelled

    func moved(_ delta: CGSize) -> Self {
        guard self == .holding || self == .cancelArmed else { return self }
        if delta.height <= -VideoNoteRecordingRules.lockSwipe { return .locked }
        return delta.width <= -VideoNoteRecordingRules.cancelSwipe ? .cancelArmed : .holding
    }
}

// Keep the initiating control in the chat hierarchy. A fullscreen presentation
// cancels the original touch and requires a second press to start recording.
struct NXRoundShutter: UIViewRepresentable {
    @Binding var press: NXRoundPress?
    let prepare: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "video", withConfiguration:
            UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)), for: .normal)
        button.accessibilityLabel = "Видеосообщение"
        button.accessibilityHint = "Удерживайте для записи, вверх — фиксация, влево — отмена"
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.1
        hold.allowableMovement = .greatestFiniteMagnitude
        button.addGestureRecognizer(hold)
        button.addTarget(context.coordinator, action: #selector(Coordinator.tap), for: .touchUpInside)
        return button
    }

    func updateUIView(_ uiView: UIButton, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor final class Coordinator: NSObject {
        var parent: NXRoundShutter
        var start = CGPoint.zero
        init(_ parent: NXRoundShutter) { self.parent = parent }

        @objc func tap() {
            guard parent.press == nil else { return }
            parent.prepare()
            parent.press = .idle
        }

        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            let point = gesture.location(in: nil)
            switch gesture.state {
            case .began:
                guard parent.press == nil else { return }
                start = point
                parent.prepare()
                parent.press = .holding
            case .changed:
                guard let current = parent.press else { return }
                let next = current.moved(CGSize(width: point.x - start.x, height: point.y - start.y))
                if next != current { parent.press = next }
            case .ended:
                if parent.press == .holding { parent.press = .released }
                if parent.press == .cancelArmed { parent.press = .cancelled }
            case .failed, .cancelled:
                if parent.press == .holding || parent.press == .cancelArmed { parent.press = .cancelled }
            default: break
            }
        }
    }
}

private struct RoundFilmstrip: View {
    let url: URL
    let duration: Double
    let position: Double
    @Binding var seek: Double?
    @State private var frames: [UIImage] = []

    var body: some View {
        GeometryReader { area in
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(0..<8, id: \.self) { i in
                        ZStack {
                            Color.white.opacity(0.14)
                            if i < frames.count {
                                Image(uiImage: frames[i]).resizable().scaledToFill()
                            }
                        }
                        .frame(width: area.size.width / 8, height: 38).clipped()
                    }
                }
                Capsule().fill(.white).frame(width: 3, height: 38)
                    .offset(x: max(0, area.size.width - 3) * min(1, max(0, position / duration)))
            }
            .clipShape(Capsule())
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                seek = duration * Double(min(1, max(0, value.location.x / max(1, area.size.width))))
            }.onEnded { _ in seek = nil })
        }
        .frame(height: 38)
        .accessibilityLabel("Прокрутить видео")
        .task(id: url) {
            frames = []
            let reader = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            reader.appliesPreferredTrackTransform = true
            reader.maximumSize = CGSize(width: 120, height: 120)
            for i in 0..<8 {
                guard !Task.isCancelled else { return }
                let time = CMTime(seconds: duration * Double(i) / 8, preferredTimescale: 600)
                if let frame = try? await reader.image(at: time), !Task.isCancelled {
                    frames.append(UIImage(cgImage: frame.image))
                }
            }
        }
    }
}

struct VideoNoteRecorderView: View {
    @Binding var press: NXRoundPress?
    let onFinish: (NXMediaDraft) -> Void
    @StateObject private var recorder = VideoNoteRecorder()
    @State private var locked = false
    @State private var preparing = true
    @State private var muted = true
    @State private var seek: Double?
    @State private var position: Double = 0
    @State private var holdActive = false
    @State private var cancelArmed = false

    private let blue = Color(red: 0.21, green: 0.48, blue: 0.94)
    private var cameraLive: Bool {
        recorder.error == nil && !preparing && recorder.isReady
            && recorder.draft == nil && !recorder.isProcessing
    }

    var body: some View {
        GeometryReader { area in
            let side = max(1, min(480, area.size.width - 24, area.size.height - 166))
            ZStack(alignment: .bottom) {
                Rectangle().fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.47)).ignoresSafeArea()
                stage(side: side)
                    .position(x: area.size.width / 2, y: max(side / 2, (area.size.height - 150) / 2))
                controls.padding(.horizontal, 18).padding(.bottom, 8)
            }
        }
        .environment(\.colorScheme, .dark)
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .onAppear { startPreparing() }
        .onChange(of: press) { _, _ in handlePress() }
        .onChange(of: recorder.isRecording) { _, recording in
            if !recording {
                locked = false
                holdActive = false
                cancelArmed = false
                if press != nil { press = .idle }
            }
        }
        .onDisappear { recorder.teardown() }
    }

    private func handlePress() {
        guard let press else { return }
        if press == .cancelled { close(); return }
        if press == .released {
            if recorder.isRecording && !locked { recorder.stop() }
            self.press = .idle
            return
        }
        guard press != .idle, cameraLive || recorder.isRecording else { return }
        locked = press == .locked
        cancelArmed = press == .cancelArmed
        if !recorder.isRecording { recorder.startRecording() }
    }

    @ViewBuilder private func stage(side: CGFloat) -> some View {
        ZStack {
            if let draft = recorder.draft {
                VideoNoteLoopPreview(url: draft.localURL, muted: muted, seek: seek, position: $position)
                    .frame(width: side, height: side)
                    .clipShape(Circle())
                    .overlay(alignment: .bottom) {
                        circle(muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                               muted ? "Включить звук" : "Выключить звук") { muted.toggle() }
                            .padding(.bottom, 10)
                    }
            } else if let error = recorder.error, !preparing {
                errorState(error)
            } else {
                VideoNotePreview(session: recorder.session,
                                 camera: recorder.isReady ? (recorder.isFrontCamera ? .front : .back) : nil)
                    .frame(width: side, height: side)
                    .clipShape(Circle())
                if !cameraLive { ProgressView().tint(.white) }
            }
            if recorder.isRecording {
                Circle().trim(from: 0, to: min(1, recorder.elapsed / VideoNoteRecordingRules.maximumDuration))
                    .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90)).padding(4).allowsHitTesting(false)
            }
        }
        .frame(width: side, height: side)
    }

    private func circle(_ symbol: String, _ label: String, blueFill: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .background(blueFill ? blue : Color.white.opacity(0.16), in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.14)))
        }.accessibilityLabel(Text(label))
    }

    @ViewBuilder private var controls: some View {
        if let draft = recorder.draft {
            VStack(alignment: .trailing, spacing: 12) {
                circle("record.circle", "Переснять видео") {
                    seek = nil
                    position = 0
                    recorder.retake()
                }
                HStack(spacing: 8) {
                    circle("trash", "Удалить запись", action: close)
                    RoundFilmstrip(url: draft.localURL, duration: max(0.5, draft.duration ?? 0),
                                   position: position, seek: $seek)
                    circle("paperplane.fill", "Отправить видеосообщение", blueFill: true) { confirm(draft) }
                }
            }
        } else {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    if cameraLive || recorder.isRecording || recorder.switching {
                        circle("camera.rotate", "Переключить камеру") { recorder.flip() }
                            .disabled(!recorder.canFlip)
                            .opacity(recorder.canFlip ? 1 : 0.45)
                    }
                    if recorder.hasTorch && cameraLive {
                        circle(recorder.torch ? "bolt.fill" : "bolt.slash", "Вспышка") {
                            recorder.setTorch(!recorder.torch)
                        }
                    }
                    Spacer()
                    if recorder.isRecording && !locked {
                        VStack(spacing: 6) {
                            Image(systemName: "lock.open")
                            Image(systemName: "chevron.up")
                        }
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 42, height: 66).background(.white.opacity(0.16), in: Capsule())
                    } else if locked && recorder.isRecording {
                        if #available(iOS 18.0, *) {
                            circle(recorder.paused ? "play.fill" : "pause.fill",
                                   recorder.paused ? "Продолжить" : "Пауза") { recorder.togglePause() }
                                .disabled(recorder.switching)
                        }
                    }
                }
                HStack(spacing: 8) {
                    if recorder.isRecording {
                        Circle().fill(.pink).frame(width: 10, height: 10)
                        Text(time).monospacedDigit()
                        if locked {
                            Button("Отмена", action: close).foregroundStyle(Color.cyan)
                        } else {
                            Text(cancelArmed ? "Отпустите для отмены" : "‹ Влево — отмена")
                                .foregroundStyle(cancelArmed ? Color.red : Color.white)
                        }
                    } else {
                        Button(action: close) {
                            Image(systemName: "xmark").frame(width: 38, height: 44)
                        }.accessibilityLabel("Закрыть")
                        Text(recorder.notice ?? (recorder.isProcessing ? "Подготовка…" :
                            (preparing ? "Запуск камеры…" : "Удерживайте для записи")))
                    }
                    Spacer(minLength: 0)
                }
                .lineLimit(1).minimumScaleFactor(0.7)
                .font(.system(size: 14.5, weight: .medium))
                .padding(.leading, 14).padding(.trailing, 65)
                .frame(height: 44).background(.white.opacity(0.15), in: Capsule())
                .overlay(alignment: .trailing) { shutter }
            }
            .padding(.bottom, 12)
        }
    }

    private var time: String {
        let cs = Int(recorder.elapsed * 100)
        return String(format: "%d:%02d,%02d", cs / 6000, cs / 100 % 60, cs % 100)
    }

    private var shutter: some View {
        Image(systemName: locked ? "arrow.up" : "record.circle")
            .font(.system(size: 25, weight: .medium))
            .frame(width: 68, height: 68)
            .background(blue, in: Circle())
            .background(Circle().fill(blue.opacity(0.28)).padding(-8))
            .background(Circle().stroke(blue.opacity(0.25), lineWidth: 10).padding(-12))
            .contentShape(Circle())
            .offset(x: 12)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    guard cameraLive || recorder.isRecording, !locked else { return }
                    if !holdActive {
                        guard !recorder.isRecording else { return }
                        holdActive = true
                        recorder.startRecording()
                    }
                    let next = NXRoundPress.holding.moved(value.translation)
                    locked = next == .locked
                    cancelArmed = next == .cancelArmed
                }
                .onEnded { _ in
                    if locked && !holdActive { stopLocked(); return }
                    guard holdActive else { return }
                    holdActive = false
                    if cancelArmed { close() }
                    else if !locked { recorder.stop() }
                })
            .opacity(cameraLive ? 1 : 0.4)
            .accessibilityLabel(locked ? "Завершить запись" : "Записать видеосообщение")
            .accessibilityAction {
                if recorder.isRecording { stopLocked() }
                else if cameraLive { locked = true; recorder.startRecording() }
            }
    }


    private func errorState(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "video.slash")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.white.opacity(0.7))
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 230)
            Button {
                startPreparing()
            } label: {
                Text("Повторить")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            if recorder.needsSettings {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Text("Открыть Настройки")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(NXColor.accent)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func startPreparing() {
        preparing = true
        Task {
            let prepareTask = Task { _ = await recorder.prepare() }
            let timeout = Task {
                do { try await Task.sleep(nanoseconds: 9_000_000_000) } catch { return }
                if preparing {
                    recorder.failPreparationIfStillNotReady()
                    preparing = false
                    Haptics.error()
                }
            }
            _ = await prepareTask.value
            timeout.cancel()
            guard press != nil else { return }
            preparing = false
            if recorder.error != nil {
                press = .idle
                Haptics.error()
            } else {
                handlePress()
            }
        }
    }

    private func stopLocked() {
        locked = false
        recorder.stop()
    }

    private func confirm(_ draft: NXMediaDraft) {
        guard let handed = recorder.takeDraft() else { return }
        locked = false
        onFinish(handed)
        press = nil
    }

    private func close() {
        locked = false
        recorder.cancel()
        press = nil
    }
}
