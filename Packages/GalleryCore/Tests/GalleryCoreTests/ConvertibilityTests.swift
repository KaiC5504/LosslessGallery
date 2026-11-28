import XCTest
import GalleryCore

final class ConvertibilityTests: XCTestCase {
    private func evaluate(_ subtypes: Set<String> = [], video: [String] = ["hvc1"],
                          audio: [String] = ["mp4a"]) -> Convertibility {
        ConvertibilityRule.evaluate(subtypes: subtypes,
                                    tracks: TrackInventory(videoCodecs: video, audioCodecs: audio))
    }

    func testHEVCWithOneAACTrackIsConvertible() {
        XCTAssertEqual(evaluate(video: ["hvc1"], audio: ["mp4a"]), .convertible)
    }

    func testH264WithoutAudioIsConvertible() {
        XCTAssertEqual(evaluate(video: ["avc1"], audio: []), .convertible)
    }

    func testHev1IsConvertible() {
        XCTAssertEqual(evaluate(video: ["hev1"]), .convertible)
    }

    func testSlowMotionStaysInPhotos() {
        XCTAssertEqual(evaluate(["highFrameRate"]), .special("slow-motion video"))
    }

    func testCinematicStaysInPhotos() {
        XCTAssertEqual(evaluate(["cinematic"]), .special("Cinematic video"))
    }

    func testSpatialStaysInPhotos() {
        XCTAssertEqual(evaluate(["spatial"]), .special("spatial video"))
    }

    func testSubtypesAreCheckedInOrder() {
        XCTAssertEqual(evaluate(["spatial", "cinematic", "highFrameRate"]), .special("slow-motion video"))
        XCTAssertEqual(evaluate(["spatial", "cinematic"]), .special("Cinematic video"))
    }

    func testUnknownSubtypesAreIgnored() {
        XCTAssertEqual(evaluate(["timelapse"]), .convertible)
    }

    func testSubtypeWinsOverTrackProblems() {
        XCTAssertEqual(evaluate(["cinematic"], video: ["hvc1", "hvc1"], audio: ["apac"]),
                       .special("Cinematic video"))
    }

    func testNoVideoTrackIsUnusual() {
        XCTAssertEqual(evaluate(video: []), .special("unusual video tracks"))
    }

    func testTwoVideoTracksAreUnusual() {
        XCTAssertEqual(evaluate(video: ["hvc1", "hvc1"]), .special("unusual video tracks"))
    }

    func testProResIsUnsupported() {
        XCTAssertEqual(evaluate(video: ["apch"]), .special("unsupported video format (apch)"))
    }

    func testVideoFormatIsCheckedBeforeAudio() {
        XCTAssertEqual(evaluate(video: ["apch"], audio: ["mp4a", "apac"]),
                       .special("unsupported video format (apch)"))
    }

    func testTwoAudioTracksStayInPhotos() {
        XCTAssertEqual(evaluate(video: ["hvc1"], audio: ["mp4a", "apac"]),
                       .special("more than one audio track"))
    }

    func testNonAACAudioIsUnsupported() {
        XCTAssertEqual(evaluate(audio: ["apac"]), .special("unsupported audio format (apac)"))
    }

    func testFourCharacterCodeIsSpelledOut() {
        XCTAssertEqual(TrackInventory.fourCharacterCode(0x6876_6331), "hvc1")
        XCTAssertEqual(TrackInventory.fourCharacterCode(0x6161_6320), "aac ")
    }

    func testUnprintableFourCharacterCodeIsShownAsHex() {
        XCTAssertEqual(TrackInventory.fourCharacterCode(0x0000_0001), "0x00000001")
    }

    func testCoreAudioAACIsReportedAsItsSampleEntry() {
        XCTAssertEqual(TrackInventory.audioCode(formatID: 0x6161_6320), "mp4a")
        XCTAssertEqual(TrackInventory.audioCode(formatID: 0x6170_6163), "apac")
    }

    func testVideoCodecNames() {
        XCTAssertEqual(TrackInventory.codecName(videoCode: "hvc1"), "hevc")
        XCTAssertEqual(TrackInventory.codecName(videoCode: "hev1"), "hevc")
        XCTAssertEqual(TrackInventory.codecName(videoCode: "avc1"), "h264")
        XCTAssertEqual(TrackInventory.codecName(videoCode: "apch"), "apch")
    }
}

final class ConversionCoverageTests: XCTestCase {
    private let verifiedAt = Fixtures.verification().verifiedAt

    private func rendition(_ role: RenditionRole, level: CompressionLevel = .looksIdentical,
                           passed: Bool? = true, verifiedAt: Date? = nil) -> Rendition {
        var made = Fixtures.rendition(role: role, verification: nil)
        made.level = level
        if let passed {
            var record = Fixtures.verification(passed: passed)
            record.verifiedAt = verifiedAt ?? self.verifiedAt
            made.verification = record
        }
        return made
    }

    private func sidecar(_ renditions: [Rendition], trashed: Bool = false) -> Sidecar {
        var made = Fixtures.sidecar(renditions: renditions)
        made.trashedAt = trashed ? verifiedAt.addingTimeInterval(60) : nil
        return made
    }

    private func photos(edited: Bool = false, modifiedSecondsBeforeCheck: TimeInterval = 600) -> PhotosVersion {
        PhotosVersion(hasEdit: edited, modifiedAt: verifiedAt.addingTimeInterval(-modifiedSecondsBeforeCheck))
    }

    func testNothingInTheVaultNeedsEveryRendition() {
        XCTAssertEqual(ConversionCoverage.rolesToConvert(sidecar: nil, photos: photos()), [.original])
        XCTAssertEqual(ConversionCoverage.rolesToConvert(sidecar: nil, photos: photos(edited: true)),
                       [.original, .edited])
        XCTAssertFalse(ConversionCoverage.isFullyConverted(nil, photos: photos()))
    }

    func testVerifiedOriginalIsFullyConverted() {
        let s = sidecar([rendition(.original)])
        XCTAssertEqual(ConversionCoverage.rolesToConvert(sidecar: s, photos: photos()), [])
        XCTAssertTrue(ConversionCoverage.isFullyConverted(s, photos: photos()))
    }

    func testEditedVideoWithOnlyTheOriginalConvertedStillNeedsTheEdit() {
        let s = sidecar([rendition(.original)])
        XCTAssertEqual(ConversionCoverage.rolesToConvert(sidecar: s, photos: photos(edited: true)), [.edited])
        XCTAssertFalse(ConversionCoverage.isFullyConverted(s, photos: photos(edited: true)))
    }

    func testEditedVideoWithOnlyTheEditConvertedStillNeedsTheOriginal() {
        let s = sidecar([rendition(.edited)])
        XCTAssertEqual(ConversionCoverage.rolesToConvert(sidecar: s, photos: photos(edited: true)), [.original])
        XCTAssertFalse(ConversionCoverage.isFullyConverted(s, photos: photos(edited: true)))
    }

    func testEditedVideoWithBothConvertedIsFullyConverted() {
        let s = sidecar([rendition(.original), rendition(.edited)])
        XCTAssertTrue(ConversionCoverage.isFullyConverted(s, photos: photos(edited: true)))
    }

    func testAChangeInPhotosAfterTheCheckNeedsConvertingAgain() {
        let s = sidecar([rendition(.original)])
        let changed = photos(modifiedSecondsBeforeCheck: -1)
        XCTAssertEqual(ConversionCoverage.rolesToConvert(sidecar: s, photos: changed), [.original])
        XCTAssertFalse(ConversionCoverage.isFullyConverted(s, photos: changed))
    }

    func testAChangeAtTheSameSecondAsTheCheckStillCounts() {
        let s = sidecar([rendition(.original)])
        XCTAssertTrue(ConversionCoverage.isFullyConverted(s, photos: photos(modifiedSecondsBeforeCheck: 0)))
    }

    func testUnknownModificationDateCountsAsChanged() {
        let s = sidecar([rendition(.original)])
        XCTAssertFalse(ConversionCoverage.isFullyConverted(s, photos: PhotosVersion(hasEdit: false, modifiedAt: nil)))
    }

    func testFailedOrUncheckedConversionDoesNotCount() {
        XCTAssertFalse(ConversionCoverage.isFullyConverted(sidecar([rendition(.original, passed: false)]),
                                                           photos: photos()))
        XCTAssertFalse(ConversionCoverage.isFullyConverted(sidecar([rendition(.original, passed: nil)]),
                                                           photos: photos()))
    }

    func testCopyStoredUntouchedIsNotAConversion() {
        let s = sidecar([rendition(.original, level: .untouched, passed: nil)])
        XCTAssertEqual(ConversionCoverage.rolesToConvert(sidecar: s, photos: photos()), [.original])
        XCTAssertFalse(ConversionCoverage.isFullyConverted(s, photos: nil))
    }

    func testTrashedItemCountsAsNotConverted() {
        let s = sidecar([rendition(.original)], trashed: true)
        XCTAssertEqual(ConversionCoverage.rolesToConvert(sidecar: s, photos: photos()), [.original])
        XCTAssertFalse(ConversionCoverage.isFullyConverted(s, photos: photos()))
        XCTAssertFalse(ConversionCoverage.isFullyConverted(s, photos: nil))
    }

    func testGoneFromPhotosIsJudgedByTheVaultAlone() {
        XCTAssertTrue(ConversionCoverage.isFullyConverted(sidecar([rendition(.original)]), photos: nil))
        XCTAssertTrue(ConversionCoverage.isFullyConverted(sidecar([rendition(.original), rendition(.edited)]),
                                                          photos: nil))
        XCTAssertFalse(ConversionCoverage.isFullyConverted(sidecar([rendition(.edited)]), photos: nil))
        XCTAssertFalse(ConversionCoverage.isFullyConverted(
            sidecar([rendition(.original), rendition(.edited, passed: false)]), photos: nil))
        XCTAssertFalse(ConversionCoverage.isFullyConverted(sidecar([]), photos: nil))
    }
}
