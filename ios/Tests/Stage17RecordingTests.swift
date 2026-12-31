//
//  Stage17RecordingTests.swift
//  NexusTests
//
//  Stage 17: чистая логика записи голосовых и видеокружков — длительность,
//  минимальный порог, удаление временных файлов, жест «удержание / отмена /
//  фиксация» и сжатие волны. Реальные AVAudioRecorder/AVCaptureSession,
//  микрофон, камера и отправка через MLS здесь не проверяются: это
//  device/SDK-уровень, для него нужны Xcode и физическое устройство.
//

import AVFoundation
import CoreGraphics
import Foundation
import XCTest
@testable import Nexus

final class Stage17RecordingTests: XCTestCase {

    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stage17-recording-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        super.tearDown()
    }

    // MARK: - Длительность

    func testVoiceDurationFormattingFloorsAndClampsNegativeValues() {
        XCTAssertEqual(VoiceRecordingRules.format(0), "0:00")
        XCTAssertEqual(VoiceRecordingRules.format(0.9), "0:00")
        XCTAssertEqual(VoiceRecordingRules.format(7.4), "0:07")
        XCTAssertEqual(VoiceRecordingRules.format(59.99), "0:59")
        XCTAssertEqual(VoiceRecordingRules.format(60), "1:00")
        XCTAssertEqual(VoiceRecordingRules.format(300), "5:00")
        XCTAssertEqual(VoiceRecordingRules.format(-3), "0:00")
    }

    func testVoiceMinimumDurationIsHalfSecondForGestureAnd35ForFile() {
        // Гест отправляет после 0.5 с, а рекордер отбраковывает даже более
        // короткий файл: кодек мог успеть записать только заголовок.
        XCTAssertEqual(VoiceRecordingRules.handsFreeThreshold, 0.5, accuracy: 0.0001)
        XCTAssertEqual(VoiceRecordingRules.minimumDuration, 0.35, accuracy: 0.0001)
        XCTAssertLessThan(VoiceRecordingRules.minimumDuration,
                          VoiceRecordingRules.handsFreeThreshold)
    }

    func testVoiceValidationRejectsTooShortAndEmptyFilesBeforeDraft() {
        XCTAssertEqual(VoiceRecordingRules.validate(duration: 0.1, fileSize: 128), .tooShort)
        XCTAssertEqual(VoiceRecordingRules.validate(duration: 0.349, fileSize: 128), .tooShort)
        // У случайного нажатия файл часто пустой; приоритет — «слишком коротко».
        XCTAssertEqual(VoiceRecordingRules.validate(duration: 0.1, fileSize: 0), .tooShort)

        XCTAssertEqual(VoiceRecordingRules.validate(duration: 0.35, fileSize: 1), .ready)
        XCTAssertEqual(VoiceRecordingRules.validate(duration: 2, fileSize: 4096), .ready)

        XCTAssertEqual(VoiceRecordingRules.validate(duration: 1, fileSize: 0), .emptyFile)
        XCTAssertEqual(VoiceRecordingRules.validate(duration: 1, fileSize: -1), .emptyFile)
    }

    func testVoiceMaximumDurationIsFiveMinutes() {
        XCTAssertEqual(VoiceRecordingRules.maximumDuration, 300, accuracy: 0.0001)
    }

    // MARK: - Видеокружок

    func testVideoNoteReleaseBeforeCameraStarts() {
        var gate = VideoNoteStopGate()
        XCTAssertFalse(gate.requestStop())
        XCTAssertFalse(gate.requestStop())
        XCTAssertTrue(gate.didStart())
        XCTAssertFalse(gate.didStart())
        XCTAssertFalse(gate.requestStop())
    }

    func testVideoNoteReleaseAfterCameraStarts() {
        var gate = VideoNoteStopGate()
        XCTAssertFalse(gate.didStart())
        XCTAssertTrue(gate.requestStop())
        XCTAssertFalse(gate.requestStop())
        XCTAssertFalse(gate.didStart())
    }

    func testVideoNoteDurationAndValidation() {
        XCTAssertEqual(VideoNoteRecordingRules.maximumDuration,
                       NXMediaLimits.videoNoteSeconds)
        XCTAssertEqual(VideoNoteRecordingRules.maximumDuration, 60, accuracy: 0.0001)
        XCTAssertEqual(VideoNoteRecordingRules.minimumDuration, 0.5, accuracy: 0.0001)

        XCTAssertEqual(VideoNoteRecordingRules.format(0), "0:00")
        XCTAssertEqual(VideoNoteRecordingRules.format(9.9), "0:09")
        XCTAssertEqual(VideoNoteRecordingRules.format(60), "1:00")
        // format() клампит длительность сверху: в UI не появится «1:37».
        XCTAssertEqual(VideoNoteRecordingRules.format(97), "1:00")
        XCTAssertEqual(VideoNoteRecordingRules.format(-2), "0:00")
    }

    func testVideoNoteClampAndReadyVerdict() {
        XCTAssertEqual(VideoNoteRecordingRules.clamp(-1), 0)
        XCTAssertEqual(VideoNoteRecordingRules.clamp(12.5), 12.5)
        XCTAssertEqual(VideoNoteRecordingRules.clamp(90), 60)

        XCTAssertEqual(VideoNoteRecordingRules.validate(duration: 0.49, fileSize: 1024), .tooShort)
        XCTAssertEqual(VideoNoteRecordingRules.validate(duration: 0.5, fileSize: 1024), .ready)
        XCTAssertEqual(VideoNoteRecordingRules.validate(duration: 3, fileSize: 0), .emptyFile)
        XCTAssertEqual(VideoNoteRecordingRules.validate(duration: 0.1, fileSize: 0), .tooShort)
    }

    // MARK: - Удаление временных файлов

    func testDiscardRemovesOnlyTheTargetFileAndIsIdempotent() throws {
        let voice = directory.appendingPathComponent("voice.m4a")
        let sibling = directory.appendingPathComponent("keep.m4a")
        try Data([1, 2, 3, 4]).write(to: voice)
        try Data([9]).write(to: sibling)

        XCTAssertEqual(RecordingFileCleanup.size(of: voice), 4)
        XCTAssertEqual(RecordingFileCleanup.size(of: sibling), 1)

        XCTAssertTrue(RecordingFileCleanup.discard(voice))
        XCTAssertFalse(FileManager.default.fileExists(atPath: voice.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path),
                      "отмена одной записи не должна трогать чужие файлы")

        // Повторная отмена/teardown после удаления — не ошибка.
        XCTAssertFalse(RecordingFileCleanup.discard(voice))
        XCTAssertFalse(RecordingFileCleanup.discard(nil))
        XCTAssertEqual(RecordingFileCleanup.size(of: nil), 0)
        XCTAssertEqual(RecordingFileCleanup.size(of: directory.appendingPathComponent("missing.m4a")), 0)
    }

    func testDiscardOfMissingFileDoesNotCrash() {
        let missing = directory.appendingPathComponent("not-created.m4a")
        XCTAssertFalse(RecordingFileCleanup.discard(missing))
        XCTAssertFalse(RecordingFileCleanup.discard(directory.appendingPathComponent("nested/never.m4a")))
    }

    // MARK: - Жест

    func testGestureCancelArmsOnlyAfterThresholdAndResetsOnCancel() {
        var gesture = VoiceRecordingGesture()
        XCTAssertEqual(gesture.release(elapsed: 2), .none)
        XCTAssertFalse(gesture.cancelArmed)

        gesture.begin()
        XCTAssertTrue(gesture.isHolding)

        gesture.update(translation: CGSize(width: -VoiceRecordingRules.cancelSwipe + 1, height: 0))
        XCTAssertFalse(gesture.cancelArmed)
        XCTAssertFalse(gesture.isLocked)

        gesture.update(translation: CGSize(width: -VoiceRecordingRules.cancelSwipe, height: 0))
        XCTAssertTrue(gesture.cancelArmed)

        // Свайп обратно вправо снимает armed-состояние до отпускания.
        gesture.update(translation: CGSize(width: -10, height: 0))
        XCTAssertFalse(gesture.cancelArmed)

        gesture.update(translation: CGSize(width: -200, height: 0))
        XCTAssertTrue(gesture.cancelArmed)
        XCTAssertEqual(gesture.release(elapsed: 5), .cancel)
        XCTAssertFalse(gesture.isHolding)
        XCTAssertFalse(gesture.cancelArmed)
        XCTAssertFalse(gesture.isLocked)
    }

    func testGestureLocksOnSwipeUpAndIgnoresCancelWhileLocked() {
        var gesture = VoiceRecordingGesture()
        gesture.begin()
        gesture.update(translation: CGSize(width: 0, height: -VoiceRecordingRules.lockSwipe + 1))
        XCTAssertFalse(gesture.isLocked)

        gesture.update(translation: CGSize(width: 0, height: -VoiceRecordingRules.lockSwipe))
        XCTAssertTrue(gesture.isLocked)
        XCTAssertFalse(gesture.cancelArmed)

        // После фиксации свайп влево больше не отменяет запись.
        gesture.update(translation: CGSize(width: -200, height: -80))
        XCTAssertFalse(gesture.cancelArmed)
        XCTAssertTrue(gesture.isLocked)

        XCTAssertEqual(gesture.release(elapsed: 1), .keepRecording)
        XCTAssertTrue(gesture.isLocked, "lock переживает отпускание пальца — запись продолжается")
        XCTAssertFalse(gesture.isHolding)

        gesture.reset()
        XCTAssertFalse(gesture.isLocked)
        XCTAssertFalse(gesture.cancelArmed)
    }

    func testGestureReleaseSendsAfterHandsFreeThresholdOrKeepsShortPress() {
        var gesture = VoiceRecordingGesture()

        gesture.begin()
        XCTAssertEqual(gesture.release(elapsed: 0.49), .keepRecording)
        XCTAssertFalse(gesture.isHolding)
        XCTAssertFalse(gesture.isLocked)

        // Короткое нажатие оставляет запись в hands-free: композер показывает
        // панель с кнопкой отправки, а не теряет запись.
        XCTAssertFalse(gesture.cancelArmed)

        gesture.begin()
        XCTAssertEqual(gesture.release(elapsed: 0.5), .send)
        XCTAssertFalse(gesture.isHolding)
        XCTAssertFalse(gesture.isLocked)
        XCTAssertFalse(gesture.cancelArmed)

        // update() вне удержания ничего не меняет.
        gesture.update(translation: CGSize(width: -500, height: -500))
        XCTAssertFalse(gesture.cancelArmed)
        XCTAssertFalse(gesture.isLocked)
    }

    // MARK: - Волна

    func testWaveformPlaceholderHasFixedBarCount() {
        XCTAssertEqual(VoiceRecordingRules.waveformBars, 48)
        let bars = VoiceRecordingRules.compactWaveform([])
        XCTAssertEqual(bars.count, 48)
        XCTAssertTrue(bars.allSatisfy { $0 == VoiceRecordingRules.minimumBar })

        let custom = VoiceRecordingRules.compactWaveform([], bars: 12)
        XCTAssertEqual(custom.count, 12)
        XCTAssertTrue(custom.allSatisfy { $0 == VoiceRecordingRules.minimumBar })
    }

    func testCompactWaveformSamplesAndClampsLevels() {
        let bars = VoiceRecordingRules.compactWaveform([0, 0.5, 1, 1.5], bars: 4)
        XCTAssertEqual(bars, [10, 50, 100, 100])

        // Один столбик — первый сэмпл; пустой ввод уже покрыт выше.
        XCTAssertEqual(VoiceRecordingRules.compactWaveform([0.77], bars: 1), [77])
    }

    func testCompactWaveformKeepsRequestedCountForLongRecordings() {
        let samples = (0..<499).map { CGFloat($0 % 100) / 100 } + [CGFloat(1)]
        let bars = VoiceRecordingRules.compactWaveform(samples, bars: 32)
        XCTAssertEqual(bars.count, 32)
        XCTAssertTrue(bars.allSatisfy { (10...100).contains($0) })
        XCTAssertEqual(bars.first, 10)
        XCTAssertEqual(bars.last, 100)
    }

    func testVoiceRecorderLegacyWaveformHelperMatchesRules() {
        let samples: [CGFloat] = [0, 0.25, 0.5, 0.75, 1]
        XCTAssertEqual(VoiceRecorder.waveform(from: samples, bars: 8),
                       VoiceRecordingRules.compactWaveform(samples, bars: 8))
        XCTAssertEqual(VoiceRecorder.waveform(from: [], bars: 8),
                       Array(repeating: VoiceRecordingRules.minimumBar, count: 8))
    }
}

extension Stage17RecordingTests {
    private final class MirrorProbe: NXVideoNoteMirrorConnection {
        var isVideoMirroringSupported = true
        var changes: [String] = []
        var automaticallyAdjustsVideoMirroring = true {
            didSet { changes.append("auto") }
        }
        var isVideoMirrored = true {
            didSet { changes.append("mirror") }
        }
    }

    func testVideoNoteFileAndRearStayReadableAfterSwitch() {
        for connection in [MirrorProbe(), MirrorProbe()] {
            NXVideoNoteOrientation.configure(connection, selfiePreview: false)
            NXVideoNoteOrientation.configure(connection, selfiePreview: false)
            XCTAssertFalse(connection.isVideoMirrored)
            XCTAssertFalse(connection.automaticallyAdjustsVideoMirroring)
            XCTAssertEqual(connection.changes, ["auto", "mirror"])
        }
        let rear = MirrorProbe()
        rear.isVideoMirrored = false
        rear.changes = []
        NXVideoNoteOrientation.configure(rear, selfiePreview: false)
        XCTAssertEqual(rear.changes, ["auto"])
        XCTAssertFalse(rear.isVideoMirrored)
    }

    func testOnlySelfieViewfinderMirrorsAndSwitchRestoresOrientation() {
        let preview = MirrorProbe()
        for front in [true, false, true, true, false] {
            NXVideoNoteOrientation.configure(preview, selfiePreview: front)
            XCTAssertEqual(preview.isVideoMirrored, front)
            XCTAssertFalse(preview.automaticallyAdjustsVideoMirroring)
        }
    }

    func testRoundHoldLockAndCancel() {
        XCTAssertEqual(NXRoundPress.holding.moved(CGSize(width: -128, height: 0)), .cancelArmed)
        XCTAssertEqual(NXRoundPress.holding.moved(CGSize(width: 0, height: -100)), .locked)
        XCTAssertEqual(NXRoundPress.locked.moved(CGSize(width: -128, height: 0)), .locked)
        XCTAssertEqual(NXRoundPress.cancelArmed.moved(.zero), .holding)
    }

    func testVideoNoteUnsupportedConnectionIsNotModified() {
        let connection = MirrorProbe()
        connection.isVideoMirroringSupported = false
        NXVideoNoteOrientation.configure(connection, selfiePreview: false)
        XCTAssertTrue(connection.changes.isEmpty)
    }
}

extension Stage17RecordingTests {
    // The test clips have opposite camera matrices and a white stripe on
    // display-left. A single global transform turns the middle clip upside down.
    func testSwitchMovieKeepsAudioAndBothLensOrientations() async throws {
        let bundle = Bundle(for: Stage17RecordingTests.self)
        let first = try XCTUnwrap(bundle.url(forResource: "switch-red", withExtension: "mov"))
        let second = try XCTUnwrap(bundle.url(forResource: "switch-blue", withExtension: "mov"))
        let url = directory.appendingPathComponent("joined.mov")
        try await RoundMovieJoin.render([first, second, first], to: url)
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 3, accuracy: 0.1)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1)
        let soundRange = try await XCTUnwrap(audio.first).load(.timeRange)
        XCTAssertGreaterThan(soundRange.duration.seconds, 2.85)
        let decoder = AVAssetImageGenerator(asset: asset)
        decoder.appliesPreferredTrackTransform = true
        decoder.requestedTimeToleranceBefore = .zero
        decoder.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 20)
        for i in 0..<3 {
            let frame = try await decoder.image(at: CMTime(seconds: Double(i) + 0.5, preferredTimescale: 600)).image
            XCTAssertGreaterThan(frame.height, frame.width)
            let context = try XCTUnwrap(CGContext(data: nil, width: 10, height: 10, bitsPerComponent: 8,
                                                  bytesPerRow: 40, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(frame, in: CGRect(x: 0, y: 0, width: 10, height: 10))
            let rgb = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            for channel in 0..<3 { XCTAssertGreaterThan(rgb[204 + channel], 200, "stripe on clip \(i)") }
            XCTAssertGreaterThan(rgb[228 + (i == 1 ? 2 : 0)], 180)
            XCTAssertLessThan(rgb[229], 60)
        }
    }

    func testSwitchMovieRejectsMissingTake() async throws {
        let bad = directory.appendingPathComponent("missing.mov")
        let result = directory.appendingPathComponent("result.mov")
        do {
            try await RoundMovieJoin.render([bad, bad], to: result)
            XCTFail("Missing takes must not produce an outgoing clip")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
        }
    }
}
