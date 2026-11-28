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

    func testPhoneEstimateIsHalfTheOriginalRoundedUp() {
        XCTAssertEqual(SpaceCheck.phoneResultEstimate(originalBytes: 1_000), 500)
        XCTAssertEqual(SpaceCheck.phoneResultEstimate(originalBytes: 1_001), 501)
        XCTAssertEqual(SpaceCheck.phoneResultEstimate(originalBytes: 1), 1)
    }

    func testPhoneEstimateOfNothingIsNothing() {
        XCTAssertEqual(SpaceCheck.phoneResultEstimate(originalBytes: 0), 0)
        XCTAssertEqual(SpaceCheck.phoneResultEstimate(originalBytes: -5), 0)
    }

    func testPhoneEstimateOfTheLargestSizeDoesNotOverflow() {
        let estimate = SpaceCheck.phoneResultEstimate(originalBytes: Int64.max)
        XCTAssertEqual(estimate, Int64.max / 2 + 1)
        XCTAssertFalse(SpaceCheck.canFit(resultBytes: estimate, freeBytes: Int64.max / 2))
    }

    func testAFourGigabyteVideoOnANearlyFullPhoneDoesNotFit() {
        let estimate = SpaceCheck.phoneResultEstimate(originalBytes: 4 << 30)
        XCTAssertFalse(SpaceCheck.canFit(resultBytes: estimate, freeBytes: 2 << 30))
        XCTAssertTrue(SpaceCheck.canFit(resultBytes: estimate, freeBytes: (2 << 30) + (200 << 20)))
    }

    func testPlausibleResultSizes() {
        XCTAssertEqual(SpaceCheck.plausibleResultSize(1), 1)
        XCTAssertEqual(SpaceCheck.plausibleResultSize(SpaceCheck.largestResult), SpaceCheck.largestResult)
    }

    func testImpossibleResultSizesAreRefused() {
        XCTAssertNil(SpaceCheck.plausibleResultSize(nil))
        XCTAssertNil(SpaceCheck.plausibleResultSize(0))
        XCTAssertNil(SpaceCheck.plausibleResultSize(-1))
        XCTAssertNil(SpaceCheck.plausibleResultSize(Int64.min))
        XCTAssertNil(SpaceCheck.plausibleResultSize(SpaceCheck.largestResult + 1))
        XCTAssertNil(SpaceCheck.plausibleResultSize(Int64.max))
    }

    func testThePlausibleCeilingPlusTheReserveCannotOverflow() {
        let (sum, overflow) = SpaceCheck.largestResult.addingReportingOverflow(200 << 20)
        XCTAssertFalse(overflow)
        XCTAssertGreaterThan(sum, SpaceCheck.largestResult)
    }
}
