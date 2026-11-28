import XCTest
import GalleryCore

final class SpaceCheckTests: XCTestCase {
    func testFitsWithTheReserveToSpare() {
        XCTAssertTrue(SpaceCheck.canFit(resultBytes: 100 << 20, freeBytes: 301 << 20))
    }

    func testDoesNotFitWhenTheReserveWouldBeEaten() {
        XCTAssertFalse(SpaceCheck.canFit(resultBytes: 100 << 20, freeBytes: 299 << 20))
    }

    func testExactlyResultPlusReserveFits() {
        XCTAssertTrue(SpaceCheck.canFit(resultBytes: 100 << 20, freeBytes: 300 << 20))
    }

    func testCustomReserve() {
        XCTAssertTrue(SpaceCheck.canFit(resultBytes: 10, freeBytes: 15, reserve: 5))
        XCTAssertFalse(SpaceCheck.canFit(resultBytes: 10, freeBytes: 14, reserve: 5))
    }

    func testNoFreeSpaceNeverFits() {
        XCTAssertFalse(SpaceCheck.canFit(resultBytes: 1, freeBytes: 0))
    }

    func testHugeValuesDoNotOverflow() {
        XCTAssertFalse(SpaceCheck.canFit(resultBytes: Int64.max, freeBytes: Int64.max))
        XCTAssertTrue(SpaceCheck.canFit(resultBytes: 0, freeBytes: Int64.max))
    }
}
