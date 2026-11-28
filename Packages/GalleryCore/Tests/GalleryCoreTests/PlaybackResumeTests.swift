import XCTest
import GalleryCore

final class PlaybackResumeTests: XCTestCase {
    func testSpeeds() {
        XCTAssertEqual(PlaybackResume.speeds, [0.25, 0.5, 1, 1.5, 2])
    }

    func testShortVideosAreNeverResumed() {
        XCTAssertNil(PlaybackResume.positionToStore(position: 30, duration: 50))
        XCTAssertNil(PlaybackResume.positionToStore(position: 30, duration: 59.9))
    }

    func testSixtySecondsIsLongEnough() {
        XCTAssertEqual(PlaybackResume.positionToStore(position: 30, duration: 60), 30)
    }

    func testStartAndEndOfAVideoAreNotStored() {
        XCTAssertNil(PlaybackResume.positionToStore(position: 3, duration: 100))
        XCTAssertNil(PlaybackResume.positionToStore(position: 96, duration: 100))
        XCTAssertNil(PlaybackResume.positionToStore(position: 0, duration: 100))
        XCTAssertNil(PlaybackResume.positionToStore(position: 100, duration: 100))
    }

    func testTheMiddleIsStored() {
        XCTAssertEqual(PlaybackResume.positionToStore(position: 40, duration: 100), 40)
        XCTAssertEqual(PlaybackResume.positionToStore(position: 5, duration: 100), 5)
        XCTAssertEqual(PlaybackResume.positionToStore(position: 95, duration: 100), 95)
    }

    func testNonsenseInputIsNotStored() {
        XCTAssertNil(PlaybackResume.positionToStore(position: .nan, duration: 100))
        XCTAssertNil(PlaybackResume.positionToStore(position: 40, duration: .nan))
        XCTAssertNil(PlaybackResume.positionToStore(position: 40, duration: .infinity))
        XCTAssertNil(PlaybackResume.positionToStore(position: -4, duration: 100))
    }
}
