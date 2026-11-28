import XCTest
import GalleryCore

final class StorageSummaryTests: XCTestCase {
    private func sidecar(_ id: Int, _ renditions: [(original: Int64, master: Int64, role: RenditionRole)],
                         level: CompressionLevel = .looksIdentical) -> Sidecar {
        let built = renditions.map { entry -> Rendition in
            var r = Fixtures.rendition(role: entry.role)
            r.level = level
            r.originalSize = entry.original
            r.masterSize = entry.master
            return r
        }
        return Fixtures.sidecar(itemID: UUID(uuidString: "3F2A9C1E-0000-4000-8000-00000000000\(id)")!, renditions: built)
    }

    func testTwoItemsOneOfThemUntouched() {
        let sidecars = [
            sidecar(1, [(487_159_799, 125_410_367, .original)]),
            sidecar(2, [(100, 100, .original)], level: .untouched),
        ]
        let summary = StorageSummary.compute(sidecars: sidecars, pendingReclaimBytes: 0)
        XCTAssertEqual(summary.originalBytes, 487_159_899)
        XCTAssertEqual(summary.currentBytes, 125_410_467)
        XCTAssertEqual(summary.savedBytes, 361_749_432)
        XCTAssertEqual(summary.savedFraction, 0.7426, accuracy: 1e-4)
        XCTAssertEqual(summary.convertedCount, 2)
    }

    func testEmptyInputIsAllZeros() {
        let summary = StorageSummary.compute(sidecars: [], pendingReclaimBytes: 0)
        XCTAssertEqual(summary, StorageSummary(convertedCount: 0, originalBytes: 0, currentBytes: 0,
                                               savedBytes: 0, savedFraction: 0, pendingReclaimBytes: 0))
    }

    func testPendingReclaimIsPassedThrough() {
        XCTAssertEqual(StorageSummary.compute(sidecars: [], pendingReclaimBytes: 123_456).pendingReclaimBytes, 123_456)
    }

    func testAnEditedItemCountsOnceAndSumsBothRenditions() {
        let item = sidecar(1, [(1_000, 400, .original), (800, 300, .edited)])
        let summary = StorageSummary.compute(sidecars: [item], pendingReclaimBytes: 0)
        XCTAssertEqual(summary.convertedCount, 1)
        XCTAssertEqual(summary.originalBytes, 1_800)
        XCTAssertEqual(summary.currentBytes, 700)
        XCTAssertEqual(summary.savedBytes, 1_100)
        XCTAssertEqual(summary.savedFraction, 1_100.0 / 1_800.0, accuracy: 1e-12)
    }

    func testItemsWithoutRenditionsAreNotCounted() {
        let bare = Fixtures.sidecar(renditions: [])
        let summary = StorageSummary.compute(sidecars: [bare], pendingReclaimBytes: 0)
        XCTAssertEqual(summary.convertedCount, 0)
        XCTAssertEqual(summary.savedFraction, 0)
    }

    func testAMasterLargerThanItsOriginalShowsNegativeSavings() {
        let summary = StorageSummary.compute(sidecars: [sidecar(1, [(100, 150, .original)])], pendingReclaimBytes: 0)
        XCTAssertEqual(summary.savedBytes, -50)
        XCTAssertEqual(summary.savedFraction, -0.5, accuracy: 1e-12)
    }
}
