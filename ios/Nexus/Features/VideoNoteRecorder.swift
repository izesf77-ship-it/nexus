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
    static func disableMirroring(_ connection: NXVideoNoteMirrorConnection) {
        guard connection.isVideoMirroringSupported else { return }
        if connection.automaticallyAdjustsVideoMirroring {
            connection.automaticallyAdjustsVideoMirroring = false
        }
        if connection.isVideoMirrored { connection.isVideoMirrored = false }
    }

    static func apply(to connection: AVCaptureConnection?) {
        guard let connection else { return }
        if connection.isVideoOrientationSupported, connection.videoOrientation != .portrait {
            connection.videoOrientation = .portrait
        }
        disableMirroring(connection)
    }
}

@MainActor
final class VideoNoteRecorder: NSObject, ObservableObject {
    @Published private(set) var isRecording = false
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
        let url = MediaOutbox.url(for: "video-note.mov")
        cancelled = false
        notice = nil
        fileURL = url
        startedAt = Date()
        elapsed = 0
        stopGate = VideoNoteStopGate()
        isRecording = true
        watch(url, starting: true)
        let output = self.output
        sessionQueue.async {
            NXVideoNoteOrientation.apply(to: output.connection(with: .video))
            output.startRecording(to: url, recordingDelegate: self)
        }
        Haptics.tap()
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
        guard isRecording, let url = fileURL else { return }
        isRecording = false
        isProcessing = true
        stopTimer()
        requestStop(url)
    }

    func cancel() {
        if isRecording || isProcessing {
            cancelled = true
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
        guard !isRecording, !isProcessing, configured, isReady, draft == nil,
              error == nil, let previous = videoInput else { return }
        let next: AVCaptureDevice.Position = isFrontCamera ? .back : .front
        let output = self.output
        isReady = false
        let session = self.session
        let generation = sessionGeneration
        sessionQueue.async {
            let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: next)
            let candidate = device.flatMap { try? AVCaptureDeviceInput(device: $0) }
            session.beginConfiguration()
            session.removeInput(previous)
            let chosen: AVCaptureDeviceInput?
            if let candidate, session.canAddInput(candidate) {
                session.addInput(candidate)
                chosen = candidate
            } else if session.canAddInput(previous) {
                session.addInput(previous)
                chosen = previous
            } else {
                chosen = nil
            }
            NXVideoNoteOrientation.apply(to: output.connection(with: .video))
            session.commitConfiguration()
            Task { @MainActor in
                guard !self.tearingDown else { return }
                self.videoInput = chosen
                guard let chosen else {
                    self.error = "Камера недоступна"
                    return
                }
                self.isFrontCamera = chosen.device.position == .front
                guard generation == self.sessionGeneration, !self.suspendedByInterruption else { return }
                self.isReady = true
                if chosen === previous { self.notice = "Не удалось переключить камеру" }
                else { Haptics.tap() }
            }
        }
    }

    private func startTimer() {
        stopTimer()
        // .common нужен, чтобы таймер шёл во время удержания пальца.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard isRecording, let startedAt else { return }
        elapsed = VideoNoteRecordingRules.clamp(Date().timeIntervalSince(startedAt))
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
        isRecording = false
        isProcessing = true
        let wasCancelled = cancelled || tearingDown
        let failed = (error as NSError?).map {
            ($0.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) != true
        } ?? false

        if wasCancelled {
            resetAfterCancelled()
            RecordingFileCleanup.discard(outputFileURL)
            return
        }

        fileURL = nil
        startedAt = nil

        if failed {
            RecordingFileCleanup.discard(outputFileURL)
            isProcessing = false
            elapsed = 0
            self.error = "Запись не удалась"
            return
        }

        guard RecordingFileCleanup.size(of: outputFileURL) > 0 else {
            RecordingFileCleanup.discard(outputFileURL)
            isProcessing = false
            elapsed = 0
            notice = "Видео не сохранилось"
            return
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
        NXVideoNoteOrientation.apply(to: uiView.videoPreviewLayer.connection)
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

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspectFill

        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .none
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

    func updateUIView(_ uiView: PlayerView, context: Context) {}

    static func dismantleUIView(_ uiView: PlayerView, coordinator: Coordinator) {
        coordinator.player?.pause()
        coordinator.player = nil
        uiView.playerLayer.player = nil
        let center = NotificationCenter.default
        for observer in coordinator.observers { center.removeObserver(observer) }
        coordinator.observers.removeAll()
    }

    final class Coordinator {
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

struct VideoNoteRecorderView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var recorder = VideoNoteRecorder()
    @State private var gesture = VoiceRecordingGesture()
    @State private var locked = false
    @State private var preparing = true

    let onFinish: (NXMediaDraft) -> Void

    init(onFinish: @escaping (NXMediaDraft) -> Void) {
        self.onFinish = onFinish
    }

    private var showingReview: Bool { recorder.draft != nil }
    private var cameraLive: Bool {
        recorder.error == nil && !preparing && recorder.isReady
            && recorder.draft == nil && !recorder.isProcessing
    }

    var body: some View {
        GeometryReader { proxy in
            let side = min(420, proxy.size.width - 44, max(200, proxy.size.height * 0.5))
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    header
                    Spacer(minLength: 8)
                    stage(side: side)
                    Spacer(minLength: 12)
                    controls
                }
                .padding(.bottom, 20)
            }
        }
        .statusBarHidden(true)
        .onAppear { startPreparing() }
        .onChange(of: recorder.isRecording) { _, recording in
            if !recording { locked = false; gesture.reset() }
        }
        .onDisappear { recorder.teardown() }
    }

    // MARK: - Сцена

    private func stage(side: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.06))
                .frame(width: side + 16, height: side + 16)

            if showingReview, let draft = recorder.draft {
                VideoNoteLoopPreview(url: draft.localURL)
                    .frame(width: side, height: side)
                    .clipShape(Circle())
                    .overlay {
                        Circle().stroke(Color.white.opacity(0.14), lineWidth: 1)
                    }
            } else if recorder.error != nil, !preparing {
                errorState(recorder.error ?? "Камера недоступна")
                    .frame(width: side, height: side)
            } else {
                // Keep one preview layer mounted through press, release and
                // finalization. Reattaching during stop can block the UI.
                VideoNotePreview(session: recorder.session,
                                 camera: recorder.isReady ? (recorder.isFrontCamera ? .front : .back) : nil)
                    .frame(width: side, height: side)
                    .clipShape(Circle())
                    .overlay {
                        if preparing || !cameraLive {
                            Circle().fill(Color.black.opacity(0.45))
                            ProgressView().tint(.white)
                        } else {
                            Circle().stroke(Color.white.opacity(0.14), lineWidth: 1)
                        }
                    }
            }

            if recorder.isRecording {
                Circle()
                    .trim(from: 0, to: min(1, recorder.elapsed / VideoNoteRecordingRules.maximumDuration))
                    .stroke(NXColor.danger, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: side + 8, height: side + 8)

                recordingBadge(side: side)
            }
        }
        .frame(width: side + 16, height: side + 16)
    }

    private func recordingBadge(side: CGFloat) -> some View {
        VStack(spacing: 2) {
            Text(VideoNoteRecordingRules.format(recorder.elapsed))
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            Text(locked ? "Зафиксировано" : (gesture.cancelArmed ? "Отпустите, чтобы отменить" : "Отпустите — предпросмотр"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(gesture.cancelArmed ? NXColor.danger : .white.opacity(0.72))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.black.opacity(0.45), in: Capsule())
        .offset(y: side * 0.33)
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

    // MARK: - Шапка

    private var header: some View {
        HStack {
            Button {
                close()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Закрыть")

            Spacer()

            Text("Видеосообщение")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)

            Spacer()

            Button {
                recorder.flip()
            } label: {
                Image(systemName: "camera.rotate")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(0.12), in: Circle())
            }
            .disabled(!canFlip)
            .opacity(canFlip ? 1 : 0.4)
            .accessibilityLabel("Переключить камеру")
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
    }

    private var canFlip: Bool {
        cameraLive && !recorder.isRecording && !recorder.isProcessing && recorder.draft == nil
    }

    // MARK: - Управление

    @ViewBuilder
    private var controls: some View {
        if showingReview, let draft = recorder.draft {
            VStack(spacing: 12) {
                Text("Проверьте кружок перед отправкой")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))

                HStack(spacing: 12) {
                    Button {
                        gesture.reset()
                        locked = false
                        recorder.retake()
                    } label: {
                        Text("Переснять")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Переснять видео")

                    Button {
                        confirm(draft)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.up")
                            Text("Отправить")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(NXColor.accentText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(NXColor.accentSolid, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Отправить видеосообщение")
                }
                .padding(.horizontal, 24)
            }
        } else if locked && recorder.isRecording {
            VStack(spacing: 12) {
                Button {
                    stopLocked()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "stop.fill")
                        Text("Завершить")
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 26)
                    .padding(.vertical, 14)
                    .background(NXColor.danger, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Завершить запись")

                Text("Запись зафиксирована")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
        } else {
            VStack(spacing: 10) {
                recordButton

                Text(hintText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(gesture.cancelArmed ? NXColor.danger : .white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)

                if let notice = recorder.notice {
                    Text(notice)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(NXColor.warning)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
            }
        }
    }

    private var hintText: String {
        if recorder.isRecording {
            return "Отпустите — предпросмотр · вверх — зафиксировать"
        }
        return "Удерживайте · вверх — зафиксировать · влево — отмена"
    }

    private var recordButton: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.35), lineWidth: 3)
                .frame(width: 82, height: 82)
            Circle()
                .fill(recorder.isRecording ? NXColor.danger : .white)
                .frame(width: recorder.isRecording ? 42 : 66,
                       height: recorder.isRecording ? 42 : 66)
                .animation(NXMotion.enabled(NXMotion.quick), value: recorder.isRecording)
        }
        .contentShape(Circle())
        .gesture(recordGesture)
        .opacity(cameraLive || recorder.isRecording ? 1 : 0.35)
        .allowsHitTesting(cameraLive || recorder.isRecording)
        .accessibilityLabel("Записать видеосообщение")
        .accessibilityHint("Удерживайте, вверх — зафиксировать, влево — отмена")
    }

    private var recordGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard recorder.error == nil, recorder.draft == nil,
                      !recorder.isProcessing, !preparing,
                      recorder.isReady, !locked else { return }
                if !gesture.isHolding {
                    gesture.begin()
                    locked = false
                    recorder.startRecording()
                }
                gesture.update(translation: value.translation)
                if gesture.isLocked { locked = true }
            }
            .onEnded { _ in
                guard gesture.isHolding else { return }
                let cancel = gesture.cancelArmed
                let wasLocked = gesture.isLocked
                gesture.reset()
                if cancel {
                    locked = false
                    // Отмена возвращает к живой камере, а не закрывает экран:
                    // можно сразу записать заново.
                    recorder.cancel()
                } else if !wasLocked {
                    recorder.stop()
                } else {
                    locked = true
                }
            }
    }

    // MARK: - Действия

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
            preparing = false
            if recorder.error != nil { Haptics.error() }
        }
    }

    private func stopLocked() {
        gesture.reset()
        locked = false
        recorder.stop()
    }

    private func confirm(_ draft: NXMediaDraft) {
        guard let handed = recorder.takeDraft() else { return }
        gesture.reset()
        locked = false
        onFinish(handed)
        dismiss()
    }

    private func close() {
        gesture.reset()
        locked = false
        recorder.cancel()
        dismiss()
    }
}
