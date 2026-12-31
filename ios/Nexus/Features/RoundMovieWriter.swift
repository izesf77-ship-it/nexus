import AVFoundation
import Foundation

/// A round owns one encoder and a single audio timeline. All mutable state,
/// including both capture delegates, runs on the same queue. Session changes
/// run on a different queue so microphone samples keep flowing during a flip.
final class RoundMovieWriter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                              AVCaptureAudioDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "nexus.round.samples", qos: .userInitiated)
    let video = AVCaptureVideoDataOutput()
    let audio = AVCaptureAudioDataOutput()
    private var active: Take?

    final class Take {
        let writer: AVAssetWriter
        private let picture: AVAssetWriterInput
        private let sound: AVAssetWriterInput
        private var first: CMTime?
        private var lastVideo: CMTime?
        private var lastAudio: CMTime?
        private var pausedAt: CMTime?
        private var removed = CMTime.zero
        private let limit = CMTime(seconds: VideoNoteRecordingRules.maximumDuration, preferredTimescale: 600)
        var started: (() -> Void)?
        var failed: (() -> Void)?

        init(url: URL) throws {
            writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            picture = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 720, AVVideoHeightKey: 1280,
                AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_500_000,
                                                   AVVideoMaxKeyFrameIntervalKey: 30]
            ])
            sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1,
                AVSampleRateKey: 44100, AVEncoderBitRateKey: 96000
            ])
            for input in [picture, sound] {
                input.expectsMediaDataInRealTime = true
                guard writer.canAdd(input) else { throw NXMediaError.corrupt("нет кодека") }
                writer.add(input)
            }
            guard writer.startWriting() else {
                throw writer.error ?? NXMediaError.corrupt("не удалось открыть видео")
            }
        }

        func pause(_ value: Bool, at now: CMTime) {
            if value {
                if pausedAt == nil { pausedAt = now }
            } else if let pausedAt {
                removed = removed + CMTimeMaximum(.zero, now - pausedAt)
                self.pausedAt = nil
            }
        }

        // Camera timestamps are on the capture session's common clock. Keep
        // gaps between lens frames (the previous frame remains visible), and
        // exclude only explicit pauses, equally for audio and video.
        @discardableResult
        func append(_ sample: CMSampleBuffer, video: Bool) -> Bool {
            guard pausedAt == nil, CMSampleBufferDataIsReady(sample) else { return false }
            let input = video ? picture : sound
            guard writer.status == .writing else { failed?(); return false }
            guard input.isReadyForMoreMediaData else { return false }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample) - removed
            guard pts.isNumeric else { return false }
            if first == nil {
                guard video else { return false }
                first = pts
                writer.startSession(atSourceTime: pts)
            }
            guard let first, pts >= first, pts - first < limit else { return false }
            if let last = video ? lastVideo : lastAudio, pts <= last { return false }
            let buffer: CMSampleBuffer
            if removed > .zero {
                // Both uncompressed capture outputs have one timing entry,
                // including PCM buffers containing multiple audio samples.
                var timing = CMSampleTimingInfo()
                var copy: CMSampleBuffer?
                guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr
                else { failed?(); return false }
                timing.presentationTimeStamp = pts
                if timing.decodeTimeStamp.isNumeric { timing.decodeTimeStamp = timing.decodeTimeStamp - removed }
                guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                      sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                      sampleBufferOut: &copy) == noErr, let copy else { failed?(); return false }
                buffer = copy
            } else {
                buffer = sample
            }
            guard input.append(buffer) else { failed?(); return false }
            if video {
                lastVideo = pts
                started?()
                started = nil
            } else { lastAudio = pts }
            return true
        }

        func finish(_ done: @escaping (Bool) -> Void) {
            guard lastVideo != nil, lastAudio != nil, writer.status == .writing else {
                cancel()
                done(false)
                return
            }
            picture.markAsFinished()
            sound.markAsFinished()
            writer.finishWriting { [writer] in done(writer.status == .completed) }
        }

        func cancel() {
            if writer.status == .writing { writer.cancelWriting() }
        }
    }

    func attach() {
        video.alwaysDiscardsLateVideoFrames = true
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        video.setSampleBufferDelegate(self, queue: queue)
        audio.setSampleBufferDelegate(self, queue: queue)
    }

    func start(url: URL, started: @escaping () -> Void, failed: @escaping () -> Void) {
        queue.async {
            do {
                let take = try Take(url: url)
                take.started = started
                take.failed = { [weak self, weak take] in
                    guard let self, let take, self.active === take else { return }
                    self.active = nil
                    take.cancel()
                    failed()
                }
                self.active = take
            } catch { failed() }
        }
    }

    func pause(_ value: Bool) {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        queue.async { self.active?.pause(value, at: now) }
    }

    func finish(_ done: @escaping (Bool) -> Void) {
        queue.async {
            let take = self.active
            self.active = nil
            guard let take else { done(false); return }
            take.finish(done)
        }
    }

    func cancel() {
        queue.async {
            self.active?.cancel()
            self.active = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        active?.append(sampleBuffer, video: output === video)
    }
}
