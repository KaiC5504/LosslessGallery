import XCTest
import GalleryCore

final class ChromaDifferenceTests: XCTestCase {
    func testIdenticalPlanesDifferByZero() {
        let plane: [UInt16] = [512, 500, 300, 700]
        XCTAssertEqual(ChromaDifference.mean(reference: plane, distorted: plane), 0)
    }

    func testMeanOfAbsoluteDifferences() {
        XCTAssertEqual(ChromaDifference.mean(reference: [100, 200, 300, 400], distorted: [110, 190, 300, 420]),
                       10.0, accuracy: 1e-12)
    }

    func testDifferenceIsSymmetric() {
        let a: [UInt16] = [0, 1023, 512]
        let b: [UInt16] = [1023, 0, 500]
        XCTAssertEqual(ChromaDifference.mean(reference: a, distorted: b),
                       ChromaDifference.mean(reference: b, distorted: a))
    }

    func testRemovingColourShowsUpAsADifference() {
        let coloured = [UInt16](repeating: 700, count: 64) + [UInt16](repeating: 300, count: 64)
        let grey = [UInt16](repeating: 512, count: 128)
        XCTAssertGreaterThan(ChromaDifference.mean(reference: coloured, distorted: grey), 100)
    }

    func testEmptyBuffersAreInfinite() {
        XCTAssertEqual(ChromaDifference.mean(reference: [], distorted: []), .infinity)
    }

    func testBuffersOfDifferentSizeAreInfinite() {
        XCTAssertEqual(ChromaDifference.mean(reference: [1, 2, 3], distorted: [1, 2]), .infinity)
    }
}
