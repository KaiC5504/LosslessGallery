import XCTest
import GalleryCore

final class JobHistoryTests: XCTestCase {
    private var made = 0

    /// Each call is one second younger than the last.
    private func job(_ state: JobState, asset: String = "asset", role: RenditionRole = .original) -> Job {
        made += 1
        let created = Date(timeIntervalSince1970: 1_800_000_000 + TimeInterval(made))
        return Job(id: UUID(), photosLocalIdentifier: asset, role: role, route: .pcAV1, preset: "smaller",
                   state: state, createdAt: created, updatedAt: created)
    }

    func testAFailedJobIsDroppedOnceTheVideoWasConvertedByALaterJob() {
        let failed = job(.failed)
        let cancelled = job(.cancelled)
        let converted = job(.committed)
        XCTAssertEqual(JobHistory.notConverted([failed, cancelled, converted]), [])
    }

    func testAFailedJobIsDroppedWhileALaterJobForTheVideoIsInTheQueue() {
        let failed = job(.failed)
        let again = job(.uploading)
        XCTAssertEqual(JobHistory.notConverted([failed, again]), [])
    }

    func testOnlyTheLatestFailureOfAVideoIsKept() {
        let first = job(.failed)
        let second = job(.failed)
        XCTAssertEqual(JobHistory.notConverted([first, second]), [second])
    }

    func testAFailureAfterAnEarlierConversionIsKept() {
        let converted = job(.committed)
        let failed = job(.failed)
        XCTAssertEqual(JobHistory.notConverted([converted, failed]), [failed])
    }

    func testOtherVideosAndTheOtherRenditionDoNotHideAFailure() {
        let failed = job(.failed)
        let edited = job(.committed, role: .edited)
        let other = job(.committed, asset: "other")
        XCTAssertEqual(JobHistory.notConverted([failed, edited, other]), [failed])
    }

    func testJobsCreatedAtTheSameMomentDoNotHideEachOther() {
        let first = job(.failed)
        var twin = job(.cancelled)
        twin.createdAt = first.createdAt
        XCTAssertEqual(Set(JobHistory.notConverted([first, twin]).map(\.id)), [first.id, twin.id])
    }

    func testTheLatestChangeComesFirst() {
        var older = job(.failed, asset: "a")
        let newer = job(.cancelled, asset: "b")
        XCTAssertEqual(JobHistory.notConverted([older, newer]), [newer, older])
        older.updatedAt = newer.updatedAt.addingTimeInterval(60)
        XCTAssertEqual(JobHistory.notConverted([older, newer]), [older, newer])
    }
}
