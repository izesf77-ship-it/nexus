//
//  VideoNoteRecorder.swift
//  NEXUS
//
//  Видеокружок: фронтальная камера, круглый предпросмотр, удержание,
//  фиксация и отмена. Пишем в mp4/mov без перекодирования в UI-потоке:
//  запись идёт на камеру, а миниатюра и метаданные считаются после остановки.
//

import Foundation
import AVFoundation
import SwiftUI
import UIKit

@MainActor
final class VideoNoteRecorder: NSObject, ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var isProcessing = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var isFrontCamera = true
    @Published var error: String?

    let session = AVCaptureSession()
    var onFinish: ((NXMediaDraft) -> Void)?

    private let output = AVCaptureMovieFileOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var timer: Timer?
    private var startedAt: Date?
    private var fileURL: URL?
    private var cancelled = false
    private var configured = false

    func prepare() async -> Bool {
        guard await Self.permission(for: .video), await Self.permission(for: .audio) else {
            error = "Нужны камера и микрофон. Разрешите доступ в Настройках."
            return false
        }
        guard !configured else { return true }
        session.beginConfiguration()
        session.sessionPreset = .high
        do {
            try addVideoInput(position: .front)
            if let audio = AVCaptureDevice.default(for: .audio) {
                let input = try AVCaptureDeviceInput(device: audio)
                if session.canAddInput(input) {
                    session.addInput(input)
                    audioInput = input
                }
            }
            if session.canAddOutput(output) {
                session.addOutput(output)
                output.maxRecordedDuration = CMTime(seconds: NXMediaLimits.videoNoteSeconds,
                                                    preferredTimescale: 600)
            }
            session.commitConfiguration()
        } catch {
            session.commitConfiguration()
            self.error = "Камера недоступна: \(error.localizedDescription)"
            return false
        }
        configured = true
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async {
            session.startRunning()
        }
        return true
    }

    func startRecording() {
        guard !isRecording, configured else { return }
        let url = MediaOutbox.url(for: "video-note.mov")
        if let connection = output.connection(with: .video),
           connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        cancelled = false
        fileURL = url
        startedAt = Date()
        elapsed = 0
        output.startRecording(to: url, recordingDelegate: self)
        isRecording = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let startedAt = self.startedAt else { return }
                self.elapsed = min(NXMediaLimits.videoNoteSeconds,
                                   Date().timeIntervalSince(startedAt))
                if self.elapsed >= NXMediaLimits.videoNoteSeconds {
                    self.stop()
                }
            }
        }
        Haptics.tap()
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        isProcessing = true
        stopTimer()
        output.stopRecording()
    }

    func cancel() {
        cancelled = true
        isRecording = false
        isProcessing = false
        stopTimer()
        if output.isRecording { output.stopRecording() }
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        fileURL = nil
        elapsed = 0
    }

    func flip() {
        guard !isRecording else { return }
        let next: AVCaptureDevice.Position = isFrontCamera ? .back : .front
        session.beginConfiguration()
        if let videoInput { session.removeInput(videoInput) }
        do {
            try addVideoInput(position: next)
            session.commitConfiguration()
            isFrontCamera = next == .front
        } catch {
            session.commitConfiguration()
            self.error = "Не удалось переключить камеру"
        }
    }

    func teardown() {
        if isRecording || output.isRecording { cancel() }
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async {
            if session.isRunning { session.stopRunning() }
        }
    }

    private func addVideoInput(position: AVCaptureDevice.Position) throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            throw NXMediaError.corrupt("камера не найдена")
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw NXMediaError.corrupt("камера занята")
        }
        session.addInput(input)
        videoInput = input
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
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
                                didFinishRecordingTo outputFileURL: URL,
                                from connections: [AVCaptureConnection],
                                error: Error?) {
        Task { @MainActor in
            self.isRecording = false
            self.stopTimer()
            let failed = (error as NSError?).map {
                ($0.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) == false
            } ?? false
            guard !self.cancelled, !failed else {
                try? FileManager.default.removeItem(at: outputFileURL)
                self.isProcessing = false
                self.fileURL = nil
                if failed, self.error == nil {
                    self.error = "Запись не удалась"
                }
                return
            }
            self.fileURL = nil
            self.elapsed = 0
            self.startedAt = nil
            if let draft = await MediaImport.video(from: outputFileURL,
                                                   name: "Видеосообщение.mov",
                                                   kind: .videoNote,
                                                   squareThumbnail: true,
                                                   copy: false) {
                self.isProcessing = false
                self.onFinish?(draft)
            } else {
                try? FileManager.default.removeItem(at: outputFileURL)
                self.isProcessing = false
                self.error = "Не удалось подготовить видео"
            }
        }
    }
}

struct VideoNotePreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        if let connection = view.videoPreviewLayer.connection,
           connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}

struct VideoNoteRecorderView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var recorder = VideoNoteRecorder()
    @State private var holding = false
    @State private var locked = false
    @State private var cancelArmed = false
    @State private var preparing = true

    let onFinish: (NXMediaDraft) -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                header
                Spacer(minLength: 12)

                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.06))
                        .frame(width: 304, height: 304)

                    if preparing {
                        ProgressView().tint(.white)
                    } else if recorder.error != nil {
                        errorState
                    } else {
                        VideoNotePreview(session: recorder.session)
                            .frame(width: 288, height: 288)
                            .clipShape(Circle())
                            .overlay {
                                Circle().stroke(Color.white.opacity(0.14), lineWidth: 1)
                            }
                            .overlay {
                                if recorder.isProcessing {
                                    ZStack {
                                        Color.black.opacity(0.45)
                                        ProgressView().tint(.white)
                                    }
                                    .clipShape(Circle())
                                }
                            }
                    }

                    Circle()
                        .trim(from: 0, to: min(1, recorder.elapsed / NXMediaLimits.videoNoteSeconds))
                        .stroke(NXColor.danger, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 300, height: 300)
                        .opacity(recorder.isRecording ? 1 : 0)

                    if recorder.isRecording {
                        VStack(spacing: 2) {
                            Text(timeString)
                                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                            Text(locked ? "Зафиксировано" : "Отпустите для отправки")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.72))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.42), in: Capsule())
                        .offset(y: 124)
                    }
                }

                Spacer(minLength: 16)
                controls
            }
            .padding(.bottom, 24)
        }
        .statusBarHidden(true)
        .onAppear {
            recorder.onFinish = { draft in
                onFinish(draft)
                dismiss()
            }
            Task {
                let ok = await recorder.prepare()
                preparing = false
                if !ok { Haptics.error() }
            }
        }
        .onDisappear { recorder.teardown() }
    }

    private var header: some View {
        HStack {
            Button {
                recorder.cancel()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(0.12), in: Circle())
            }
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
            .disabled(recorder.isRecording)
            .opacity(recorder.isRecording ? 0.4 : 1)
            .accessibilityLabel("Переключить камеру")
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if locked && recorder.isRecording {
                Button {
                    recorder.stop()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "stop.fill")
                        Text("Отправить")
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 26)
                    .padding(.vertical, 14)
                    .background(NXColor.danger, in: Capsule())
                }
            } else {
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
                .opacity(preparing || recorder.error != nil ? 0.35 : 1)
                .allowsHitTesting(!preparing && recorder.error == nil)

                Text(cancelArmed ? "Отпустите, чтобы отменить"
                                 : "Удерживайте · вверх — зафиксировать · влево — отмена")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(cancelArmed ? NXColor.danger : .white.opacity(0.55))
            }
        }
    }

    private var recordGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !preparing, recorder.error == nil else { return }
                if !holding {
                    holding = true
                    recorder.startRecording()
                }
                if value.translation.height < -52 { locked = true }
                cancelArmed = value.translation.width < -90
            }
            .onEnded { _ in
                holding = false
                if cancelArmed {
                    recorder.cancel()
                    dismiss()
                } else if !locked {
                    recorder.stop()
                }
            }
    }

    private var errorState: some View {
        VStack(spacing: 14) {
            Image(systemName: "video.slash")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.white.opacity(0.7))
            Text(recorder.error ?? "Камера недоступна")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 240)
            Button("Открыть Настройки") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(NXColor.accent)
        }
    }

    private var timeString: String {
        let total = Int(recorder.elapsed.rounded())
        return String(format: "0:%02d", total)
    }
}
