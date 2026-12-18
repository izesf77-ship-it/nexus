//
//  Stage17ChatUITests.swift
//  NexusTests
//
//  Stage 17: геометрия чата. Тесты чистые — без UIKit-иерархии, плеера и
//  сети: размеры фото/голоса/кружка, компактность пузыря вложения, порог
//  свайпа «назад» и состояния встроенного видеосообщения.
//

import XCTest
@testable import Nexus

final class Stage17ChatUITests: XCTestCase {

    private func media(_ kind: NXMediaKind,
                       width: Int? = nil,
                       height: Int? = nil,
                       duration: Double? = nil,
                       waveform: [Int]? = nil) -> NXMedia {
        NXMedia(mediaId: "media-\(UUID().uuidString)",
                kind: kind,
                name: "test.bin",
                mime: "application/octet-stream",
                size: 1024,
                width: width,
                height: height,
                duration: duration,
                waveform: waveform)
    }

    // MARK: - Ширина ленты

    func testLaneWidthLeavesRoomForGuttersAndSpacing() {
        // 393 − 20 (поля строки) − 52 (зазор) − 20 (поля пузыря) = 301,
        // но ширина пузыря без полей ограничена 300.
        XCTAssertEqual(NXChatMetrics.mediaAvailableWidth(transcriptWidth: 393), 300)
        XCTAssertEqual(NXChatMetrics.mediaAvailableWidth(transcriptWidth: 390), 298)
        XCTAssertEqual(NXChatMetrics.mediaAvailableWidth(transcriptWidth: 320), 228)
        XCTAssertEqual(NXChatMetrics.mediaAvailableWidth(transcriptWidth: 250), 158)
        XCTAssertEqual(NXChatMetrics.mediaAvailableWidth(transcriptWidth: 100), 96)
        // Нулевая/неизвестная ширина — запасная ширина iPhone, а не 0.
        XCTAssertEqual(NXChatMetrics.mediaAvailableWidth(transcriptWidth: 0),
                       NXChatMetrics.mediaAvailableWidth(transcriptWidth: 393))
    }

    // MARK: - Фото

    func testLandscapePhotoFillsAvailableWidthWithExactAspect() {
        let size = NXPhotoBubbleLayout.size(pixelWidth: 1600, pixelHeight: 900,
                                            availableWidth: 298)
        XCTAssertEqual(size.width, 230)
        XCTAssertEqual(size.height, 129) // 230 / (16/9) = 129.375 → 129
        XCTAssertEqual(size.width / size.height, 16.0 / 9.0, accuracy: 0.02)
        XCTAssertLessThanOrEqual(size.width, 230)
        XCTAssertLessThanOrEqual(size.height, 300)
    }

    func testPortraitPhotoIsCappedByHeight() {
        let size = NXPhotoBubbleLayout.size(pixelWidth: 1080, pixelHeight: 1920,
                                            availableWidth: 298)
        // 300 * 0.5625 = 168.75 → 169; высота ровно 300.
        XCTAssertEqual(size.width, 169)
        XCTAssertEqual(size.height, 300)
        XCTAssertLessThanOrEqual(size.width, 230)
        XCTAssertLessThanOrEqual(size.height, 300)
        XCTAssertEqual(size.width / size.height, 0.5625, accuracy: 0.01)
    }

    func testSquarePhotoIsCompactAndNotWiderThanTheLane() {
        let square = media(.photo, width: 1000, height: 1000)
        let size = NXPhotoBubbleLayout.size(pixelWidth: 1000, pixelHeight: 1000,
                                            availableWidth: 298)
        XCTAssertEqual(size, CGSize(width: 230, height: 230))
        XCTAssertEqual(NXChatBubbleLayout.contentWidth(for: square, transcriptWidth: 393), 230)
    }

    func testNarrowContainerShrinksPhotoInsteadOfOverflowing() {
        let size = NXPhotoBubbleLayout.size(pixelWidth: 1000, pixelHeight: 750,
                                            availableWidth: 180)
        XCTAssertEqual(size.width, 180)
        XCTAssertEqual(size.height, 135)
        XCTAssertLessThanOrEqual(size.width, 180)
    }

    func testMissingDimensionsFallBackToFourThirds() {
        let size = NXPhotoBubbleLayout.size(pixelWidth: nil, pixelHeight: nil,
                                            availableWidth: 298)
        XCTAssertEqual(size.width, 230)
        XCTAssertEqual(size.height, 173) // 230 / (4/3) = 172.5 → 173
    }

    func testExtremeAspectsAreClampedAndCroppedNotStretched() {
        let panorama = NXPhotoBubbleLayout.size(pixelWidth: 4000, pixelHeight: 1000,
                                                availableWidth: 298)
        XCTAssertEqual(panorama.width, 230)
        XCTAssertEqual(panorama.height, 121) // 230 / 1.9 = 121.05 → 121

        let screenshot = NXPhotoBubbleLayout.size(pixelWidth: 500, pixelHeight: 4000,
                                                  availableWidth: 298)
        XCTAssertEqual(screenshot.width, 165) // 300 * 0.55
        XCTAssertEqual(screenshot.height, 300)
    }

    func testPhotoSizeNeverExceedsNarrowAvailableWidth() {
        let aspects: [(Int, Int)] = [(4000, 1000), (1000, 4000), (1000, 1000),
                                     (1600, 900), (300, 2000), (1080, 1920)]
        for available in [CGFloat(96), 120, 180, 230, 298, 400] {
            for (width, height) in aspects {
                let size = NXPhotoBubbleLayout.size(pixelWidth: width, pixelHeight: height,
                                                    availableWidth: available)
                XCTAssertLessThanOrEqual(size.width, available + 0.5,
                                         "\(width)x\(height) @ \(available)")
                XCTAssertLessThanOrEqual(size.height, NXPhotoBubbleLayout.maxHeight,
                                         "\(width)x\(height) @ \(available)")
                XCTAssertGreaterThan(size.width, 0)
                XCTAssertGreaterThan(size.height, 0)
            }
        }
    }

    // MARK: - Пузырь вложения «по содержимому»

    func testMediaOnlyBubbleHugsPhotoInsteadOfStretchingToBubbleMax() {
        let photo = media(.photo, width: 1000, height: 1000)
        // 230 (фото) + 2×10 (поля пузыря) = 250. Раньше пузырь был 320 pt:
        // фото 230 слева и 70 pt пустоты справа.
        XCTAssertEqual(NXChatBubbleLayout.mediaOnlyBubbleWidth(for: photo, transcriptWidth: 393), 250)
        XCTAssertLessThan(NXChatBubbleLayout.mediaOnlyBubbleWidth(for: photo, transcriptWidth: 393),
                          NXMetric.bubbleMaxWidth)
        let row = 2 * NXChatMetrics.rowHorizontalPadding
            + NXChatMetrics.oppositeSideGap
            + NXChatBubbleLayout.mediaOnlyBubbleWidth(for: photo, transcriptWidth: 393)
        XCTAssertLessThanOrEqual(row, 393)
    }

    func testMediaOnlyBubbleFitsNarrowScreenExactly() {
        let photo = media(.photo, width: 1000, height: 1000)
        let bubble = NXChatBubbleLayout.mediaOnlyBubbleWidth(for: photo, transcriptWidth: 320)
        XCTAssertEqual(bubble, 248) // 228 (доступно) + 20
        let row = 2 * NXChatMetrics.rowHorizontalPadding
            + NXChatMetrics.oppositeSideGap
            + bubble
        XCTAssertLessThanOrEqual(row, 320)
    }

    func testVoiceAndVideoNoteBubblesAreCompact() {
        let voice = media(.voice, duration: 12)
        XCTAssertEqual(NXChatBubbleLayout.mediaOnlyBubbleWidth(for: voice, transcriptWidth: 393),
                       169 + 20)
        let note = media(.videoNote, width: 480, height: 480, duration: 7)
        XCTAssertEqual(NXChatBubbleLayout.mediaOnlyBubbleWidth(for: note, transcriptWidth: 393),
                       170 + 20)
    }

    // MARK: - Голосовое

    func testVoiceBubbleWidthIsCompactAndContentSized() {
        let voice = media(.voice, duration: 12)
        let width = NXAudioBubbleLayout.width(for: voice)
        // 36 (кнопка) + 9 (зазор) + 124 (28 столбиков: 28×2.5 + 27×2).
        XCTAssertEqual(width, 169)
        XCTAssertLessThan(width, 214, "старая фиксированная ширина была 214")
        XCTAssertEqual(NXAudioBubbleLayout.displayBars(for: nil).count, 28)
        XCTAssertEqual(NXAudioBubbleLayout.waveformWidth(barCount: 28), 124)
        XCTAssertEqual(NXChatBubbleLayout.contentWidth(for: voice, transcriptWidth: 393), 169)
    }

    func testWaveformDownsamplesLongAndPadsShortVoice() {
        let long = Array(repeating: 50, count: 48)
        let bars = NXAudioBubbleLayout.displayBars(for: long)
        XCTAssertEqual(bars.count, NXAudioBubbleLayout.maxBars)
        XCTAssertTrue(bars.allSatisfy { $0 == 50 })

        let short = [10, 20, 30, 40]
        let padded = NXAudioBubbleLayout.displayBars(for: short)
        XCTAssertEqual(padded.count, NXAudioBubbleLayout.minBars)
        XCTAssertEqual(Array(padded.suffix(4)), short)
        XCTAssertEqual(padded.first, NXAudioBubbleLayout.placeholderBar)

        // 12 столбиков укладываются в минимальную ширину волны 96.
        XCTAssertEqual(NXAudioBubbleLayout.waveformWidth(barCount: 12), 96)
        XCTAssertEqual(NXAudioBubbleLayout.width(for: media(.voice, duration: 3, waveform: short)),
                       36 + 9 + 96)
    }

    func testWaveformWidthClampsToReasonableRange() {
        XCTAssertEqual(NXAudioBubbleLayout.waveformWidth(barCount: 1), 96)
        XCTAssertEqual(NXAudioBubbleLayout.waveformWidth(barCount: 60), 150)
        for count in [12, 16, 24, 28] {
            let width = NXAudioBubbleLayout.waveformWidth(barCount: count)
            XCTAssertGreaterThanOrEqual(width, NXAudioBubbleLayout.minWaveformWidth)
            XCTAssertLessThanOrEqual(width, NXAudioBubbleLayout.maxWaveformWidth)
        }
    }

    func testWaveformMetricsNeverOverflowTheirWidth() {
        for count in [1, 4, 12, 16, 28, 32] {
            for width in [CGFloat(96), 110, 124, 150] {
                let metrics = WaveformView.metrics(count: count, width: width)
                let used = CGFloat(count) * metrics.bar
                    + CGFloat(max(count - 1, 0)) * metrics.spacing
                XCTAssertLessThanOrEqual(used, width + 0.001, "count \(count), width \(width)")
                XCTAssertGreaterThan(metrics.bar, 0)
            }
        }
        let spread = WaveformView.metrics(count: 12, width: 96)
        XCTAssertLessThanOrEqual(spread.bar, 3.5 + 0.0001)
    }

    // MARK: - Документы

    func testDocumentWidthFitsNarrowLane() {
        XCTAssertEqual(NXDocumentBubbleLayout.width(availableWidth: 298), 230)
        XCTAssertEqual(NXDocumentBubbleLayout.width(availableWidth: 180), 180)
        let document = media(.document)
        XCTAssertEqual(NXChatBubbleLayout.contentWidth(for: document, transcriptWidth: 320), 228)
    }

    // MARK: - Видеокружок

    func testVideoNoteSideAndPlayingScale() {
        XCTAssertEqual(NXVideoNoteBubbleLayout.side(availableWidth: 298), 170)
        XCTAssertEqual(NXVideoNoteBubbleLayout.side(availableWidth: 120), 120)
        XCTAssertEqual(NXVideoNoteBubbleLayout.side(availableWidth: 60), 60,
                       "на узком экране кружок сжимается, а не вылезает")

        XCTAssertEqual(NXVideoNoteBubbleLayout.scale(isPlaying: true), 1.08, accuracy: 0.0001)
        XCTAssertEqual(NXVideoNoteBubbleLayout.scale(isPlaying: false), 1)
        // «Небольшое» увеличение: больше 1, но не больше 12 %.
        XCTAssertGreaterThan(NXVideoNoteBubbleLayout.scale(isPlaying: true), 1)
        XCTAssertLessThanOrEqual(NXVideoNoteBubbleLayout.scale(isPlaying: true), 1.12)
    }

    func testVideoNoteTapStateMachine() {
        XCTAssertEqual(NXVideoNotePlayback.idle.tapAction(isPrepared: false), .load)
        XCTAssertEqual(NXVideoNotePlayback.loading.tapAction(isPrepared: false), .busy)
        XCTAssertEqual(NXVideoNotePlayback.playing.tapAction(isPrepared: true), .pause)
        XCTAssertEqual(NXVideoNotePlayback.paused.tapAction(isPrepared: true), .play)
        XCTAssertEqual(NXVideoNotePlayback.paused.tapAction(isPrepared: false), .load)
        XCTAssertEqual(NXVideoNotePlayback.failed.tapAction(isPrepared: false), .retry)

        XCTAssertTrue(NXVideoNotePlayback.loading.isActive)
        XCTAssertTrue(NXVideoNotePlayback.playing.isActive)
        XCTAssertTrue(NXVideoNotePlayback.paused.isActive)
        XCTAssertFalse(NXVideoNotePlayback.idle.isActive)
        XCTAssertFalse(NXVideoNotePlayback.failed.isActive)
    }

    // MARK: - Свайп «назад»

    func testEdgeSwipeStartsOnlyAtLeftEdge() {
        XCTAssertNil(NXEdgeSwipeBack.offset(startX: 23,
                                            translation: CGSize(width: 80, height: 2)),
                     "жест, начатый не у края, не должен двигать экран")
        XCTAssertNil(NXEdgeSwipeBack.offset(startX: 120,
                                            translation: CGSize(width: 80, height: 2)))
        XCTAssertEqual(NXEdgeSwipeBack.offset(startX: 0,
                                              translation: CGSize(width: 80, height: 2)), 80)
        XCTAssertEqual(NXEdgeSwipeBack.offset(startX: 22,
                                              translation: CGSize(width: 40, height: 3)), 40)
    }

    func testEdgeSwipeIgnoresVerticalAndLeftwardMotion() {
        XCTAssertNil(NXEdgeSwipeBack.offset(startX: 10,
                                            translation: CGSize(width: -30, height: 0)))
        XCTAssertNil(NXEdgeSwipeBack.offset(startX: 10,
                                            translation: CGSize(width: 10, height: 40)),
                     "вертикальная прокрутка у края не должна двигать экран")
        XCTAssertNil(NXEdgeSwipeBack.offset(startX: 10,
                                            translation: CGSize(width: 20, height: 20)))
        XCTAssertEqual(NXEdgeSwipeBack.offset(startX: 10,
                                              translation: CGSize(width: 30, height: 5)), 30)
    }

    func testEdgeSwipeThresholdIsWidthAware() {
        XCTAssertEqual(NXEdgeSwipeBack.threshold(containerWidth: 320), 89.6, accuracy: 0.001)
        XCTAssertEqual(NXEdgeSwipeBack.threshold(containerWidth: 390), 109.2, accuracy: 0.001)
        XCTAssertEqual(NXEdgeSwipeBack.threshold(containerWidth: 768), 120)
        XCTAssertEqual(NXEdgeSwipeBack.threshold(containerWidth: 0),
                       NXEdgeSwipeBack.fallbackWidth * NXEdgeSwipeBack.dismissFraction,
                       accuracy: 0.001)

        XCTAssertFalse(NXEdgeSwipeBack.shouldDismiss(offset: 60, containerWidth: 390))
        XCTAssertFalse(NXEdgeSwipeBack.shouldDismiss(offset: 80, containerWidth: 320))
        XCTAssertTrue(NXEdgeSwipeBack.shouldDismiss(offset: 90, containerWidth: 320))
        XCTAssertTrue(NXEdgeSwipeBack.shouldDismiss(offset: 110, containerWidth: 390))
        XCTAssertTrue(NXEdgeSwipeBack.shouldDismiss(offset: 200, containerWidth: 320))
    }
}

final class NXChatFilterTests: XCTestCase {
    func testUsername() {
        let filter = NXChatFilter("  @LiSa\n", unreadOnly: false)
        XCTAssertTrue(filter.matches(title: "Лиза", username: "lisa25", unread: 0))
        XCTAssertTrue(filter.searchesPeople)
    }

    func testUnicodeTitle() {
        XCTAssertTrue(NXChatFilter("друз", unreadOnly: false)
            .matches(title: "Друзья", username: nil, unread: 0))
    }

    func testThreshold() {
        XCTAssertFalse(NXChatFilter(" @ab ", unreadOnly: false).searchesPeople)
        XCTAssertTrue(NXChatFilter(" @abc ", unreadOnly: false).searchesPeople)
    }

    func testUnreadOnly() {
        let filter = NXChatFilter("чай", unreadOnly: true)
        XCTAssertFalse(filter.searchesPeople)
        XCTAssertFalse(filter.matches(title: "Чай", username: nil, unread: 0))
        XCTAssertTrue(filter.matches(title: "Чай", username: nil, unread: 1))
        XCTAssertFalse(filter.matches(title: "Кофе", username: nil, unread: 5))
    }

    func testBlank() {
        XCTAssertTrue(NXChatFilter("  \n", unreadOnly: false)
            .matches(title: "", username: nil, unread: 0))
        XCTAssertFalse(NXChatFilter("", unreadOnly: true)
            .matches(title: "Чат", username: nil, unread: 0))
    }

    func testAvatarPalette() {
        let pair = NXAvatarPalette.colors(for: "А")
        XCTAssertEqual(pair.0, 0xB45432)
        XCTAssertEqual(pair.1, 0x983B32)
    }
}

final class NXParityTests: XCTestCase {
    func testVisibilityExceptions() {
        var value = APIPresencePrivacy(privacy: "contacts", allow: ["a", "b"], never: ["c"])
        value.setException("b", allowed: false)
        XCTAssertEqual(value.allow, ["a"])
        XCTAssertEqual(value.never, ["c", "b"])
        value.setException("c", allowed: true)
        value.setException("c", allowed: true)
        XCTAssertEqual(value.allow, ["a", "c"])
        value.setException("b", allowed: nil)
        XCTAssertTrue(value.never.isEmpty)
        XCTAssertEqual(value.privacy, "contacts")
    }

    func testRevocationFormat() {
        XCTAssertEqual(APIDevice.revocationMessage(userId: "alice", deviceId: "phone", issuedAt: "now"),
                       "nexus-revoke-v1|alice|phone|now")
    }

    func testEmailCode() {
        XCTAssertEqual(OTPCode.normalize("12 3-45 67"), "123456")
        XCTAssertEqual(OTPCode.normalize("x９a"), "")
    }

    func testFreshForward() {
        for kind in NXMediaKind.allCases {
            let item = NXMedia(mediaId: "old", attachmentId: "original", kind: kind, name: "test.bin",
                               mime: "application/octet-stream", size: 41, key: Data([1]), noncePrefix: Data([2]),
                               cipherSHA256: Data([3]), duration: 7, waveform: [1, 2],
                               localPath: "/outbox/old", cipherPath: "/encrypted", uploadId: "old-upload")
            let file = URL(fileURLWithPath: "/cache/test")
            let fresh = item.newForward(localFile: file)
            XCTAssertNotEqual(fresh.mediaId, item.mediaId)
            XCTAssertNotEqual(fresh.mediaId, item.newForward(localFile: file).mediaId)
            XCTAssertEqual(fresh.localPath, file.path)
            XCTAssertEqual(fresh.kind, kind)
            XCTAssertEqual(fresh.name, item.name)
            XCTAssertEqual(fresh.waveform, item.waveform)
            XCTAssertNil(fresh.attachmentId)
            XCTAssertNil(fresh.cipherPath)
            XCTAssertNil(fresh.uploadId)
            XCTAssertTrue(fresh.key.isEmpty && fresh.noncePrefix.isEmpty && fresh.cipherSHA256.isEmpty)
        }
    }
}

final class NXPackageTests: XCTestCase {
    func testThemeCatalogRoundTrip() throws {
        let themes = NXThemeCatalog.builtIn
        XCTAssertEqual(themes.count, 14)
        XCTAssertEqual(Set(themes.map(\.id)).count, themes.count)
        for theme in themes {
            let bytes = try NXThemePackage.encodePackage(theme)
            XCTAssertEqual(try NXThemePackage.decodePackage(bytes), theme)
            XCTAssertTrue(theme.matches(theme.name))
        }
    }

    func testThemeRejectsBadInput() throws {
        XCTAssertThrowsError(try NXThemePackage.decodePackage(Data(count: 65537)))
        XCTAssertThrowsError(try NXThemePackage.decodePackage(Data("{}".utf8)))
        var invalid = NXTheme.nexus
        invalid.wallpaper = "missing"
        XCTAssertThrowsError(try NXThemePackage.decodePackage(JSONEncoder().encode(invalid)))
        invalid = .nexus
        invalid.bubble.radius = 31
        XCTAssertThrowsError(try NXThemePackage.encodePackage(invalid))
    }
}
