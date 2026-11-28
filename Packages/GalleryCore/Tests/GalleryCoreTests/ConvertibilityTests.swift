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
