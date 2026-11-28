import XCTest
import GalleryCore

final class HEVCPlanTests: XCTestCase {
    func testHalfOfTheSourceBitrateRoundsDown() {
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: 10_449_435, fraction: 0.5), 5_224_717)
    }

    func testLowBitratesAreRaisedToTheFloor() {
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: 1_200_000, fraction: 0.5), 1_000_000)
    }

    func testTheFloorItselfIsKept() {
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: 2_000_000, fraction: 0.5), 1_000_000)
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: 2_000_002, fraction: 0.5), 1_000_001)
    }

    func testFractionScalesTheTarget() {
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: 40_000_000, fraction: 0.25), 10_000_000)
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: 40_000_000, fraction: 1), 40_000_000)
    }

    func testUnusableInputsFallBackToTheFloor() {
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: .nan, fraction: 0.5), 1_000_000)
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: .infinity, fraction: 0.5), 1_000_000)
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: 0, fraction: 0.5), 1_000_000)
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: -5_000_000, fraction: 0.5), 1_000_000)
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: -1e300, fraction: 0.5), 1_000_000)
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: -.greatestFiniteMagnitude, fraction: 1), 1_000_000)
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: 1e6, fraction: .nan), 1_000_000)
        XCTAssertEqual(HEVCPlan.targetBitrate(sourceBitsPerSecond: 1e6, fraction: -1e300), 1_000_000)
    }

    func testHugeSourcesDoNotTrap() {
        XCTAssertGreaterThan(HEVCPlan.targetBitrate(sourceBitsPerSecond: 1e300, fraction: 0.5), 1_000_000)
        XCTAssertGreaterThan(HEVCPlan.targetBitrate(sourceBitsPerSecond: .greatestFiniteMagnitude, fraction: 1), 1_000_000)
    }
}
