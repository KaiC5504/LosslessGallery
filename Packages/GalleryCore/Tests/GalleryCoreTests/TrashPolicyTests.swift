import XCTest
import GalleryCore

final class TrashPolicyTests: XCTestCase {
    private let trashedAt = Fixtures.captureDate

    func testKeepsThirtyDays() {
        XCTAssertEqual(TrashPolicy.keepDays, 30)
        XCTAssertEqual(TrashPolicy.removalDate(trashedAt: trashedAt), trashedAt.addingTimeInterval(30 * 86_400))
    }

    func testExpiryIsInclusiveAtTheRemovalDate() {
        let removal = TrashPolicy.removalDate(trashedAt: trashedAt)
        XCTAssertFalse(TrashPolicy.isExpired(trashedAt: trashedAt, now: removal.addingTimeInterval(-1)))
        XCTAssertTrue(TrashPolicy.isExpired(trashedAt: trashedAt, now: removal))
        XCTAssertTrue(TrashPolicy.isExpired(trashedAt: trashedAt, now: removal.addingTimeInterval(1)))
        XCTAssertFalse(TrashPolicy.isExpired(trashedAt: trashedAt, now: trashedAt))
    }

    func testAClockSetBeforeTheTrashDateNeverExpires() {
        XCTAssertFalse(TrashPolicy.isExpired(trashedAt: trashedAt, now: trashedAt.addingTimeInterval(-86_400 * 90)))
    }
}
