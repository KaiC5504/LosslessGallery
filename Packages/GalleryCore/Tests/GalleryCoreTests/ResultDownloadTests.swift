import XCTest
import GalleryCore

final class ResultDownloadTests: XCTestCase {
    func testResumeOffsetKeepsOnlyWhatIsAskedForAndOnDisk() {
        XCTAssertEqual(ResultDownload.resumeOffset(resumeFrom: 50, onDisk: 80, expectedSize: 100), 50)
        XCTAssertEqual(ResultDownload.resumeOffset(resumeFrom: 80, onDisk: 50, expectedSize: 100), 50)
        XCTAssertEqual(ResultDownload.resumeOffset(resumeFrom: -5, onDisk: 50, expectedSize: 100), 0)
        XCTAssertEqual(ResultDownload.resumeOffset(resumeFrom: 100, onDisk: 100, expectedSize: 100), 100)
        // Longer than the result: not this file, start again.
        XCTAssertEqual(ResultDownload.resumeOffset(resumeFrom: 120, onDisk: 120, expectedSize: 100), 0)
    }

    func testA206MustBeExactlyTheRestOfTheResult() throws {
        XCTAssertEqual(try ResultDownload.bodyUse(status: 206, contentRange: "bytes 40-99/100", start: 40,
                                                  expectedSize: 100), .append)
        let wrong = ["bytes 41-99/100", "bytes 40-98/100", "bytes 40-99/101", "bytes 40-120/121", "bytes */100", nil]
        for header in wrong {
            XCTAssertThrowsError(try ResultDownload.bodyUse(status: 206, contentRange: header, start: 40,
                                                            expectedSize: 100), header ?? "nil") { error in
                XCTAssertEqual(error as? HelperError, .badRange)
            }
        }
    }

    func testA200ReplacesAndOtherStatusesCarryNoFile() throws {
        XCTAssertEqual(try ResultDownload.bodyUse(status: 200, contentRange: nil, start: 40, expectedSize: 100), .replace)
        for status in [409, 416, 404, 401, 500, 302] {
            XCTAssertNil(try ResultDownload.bodyUse(status: status, contentRange: nil, start: 40, expectedSize: 100))
        }
    }

    func testWritesStopAtTheExpectedSize() {
        XCTAssertTrue(ResultDownload.fits(written: 90, adding: 10, expectedSize: 100))
        XCTAssertFalse(ResultDownload.fits(written: 90, adding: 11, expectedSize: 100))
        XCTAssertFalse(ResultDownload.fits(written: 101, adding: 0, expectedSize: 100))
        XCTAssertTrue(ResultDownload.fits(written: 0, adding: 0, expectedSize: 100))
        XCTAssertFalse(ResultDownload.fits(written: 0, adding: Int.max, expectedSize: 100))
    }

    func testSpaceIsNeededForTheRestPlusTheReserve() {
        let reserve: Int64 = 200 << 20
        XCTAssertNil(ResultDownload.spaceProblem(position: 0, expectedSize: 1_000, freeBytes: reserve + 1_000))
        XCTAssertEqual(ResultDownload.spaceProblem(position: 0, expectedSize: 1_000, freeBytes: reserve + 999),
                       .notEnoughSpace(needed: 1_000, available: reserve + 999))
        XCTAssertNil(ResultDownload.spaceProblem(position: 400, expectedSize: 1_000, freeBytes: reserve + 600))
        XCTAssertNil(ResultDownload.spaceProblem(position: 0, expectedSize: 1 << 40, freeBytes: nil))
        // A helper that reports an absurd size is refused before anything is written.
        XCTAssertNotNil(ResultDownload.spaceProblem(position: 0, expectedSize: Int64.max, freeBytes: 1 << 40))
    }

    func testOnlyResumableFailuresKeepThePartialFile() {
        XCTAssertTrue(ResultDownload.keepsPartialFile(after: HelperError.unreachable))
        XCTAssertTrue(ResultDownload.keepsPartialFile(after: CancellationError()))
        XCTAssertTrue(ResultDownload.keepsPartialFile(after: ResultDownloadError.notEnoughSpace(needed: 1, available: 0)))
        for error: Error in [HelperError.resultMismatch, HelperError.badRange, HelperError.unknownJob,
                             HelperError.untrusted, CocoaError(.fileWriteOutOfSpace)] {
            XCTAssertFalse(ResultDownload.keepsPartialFile(after: error), "\(error)")
        }
    }

    func testContentRangeParsing() {
        XCTAssertEqual(HelperAPI.contentRange("bytes 2-5/121420").map { [$0.first, $0.last, $0.total] }, [2, 5, 121420])
        for header in ["bytes */121420", "bytes 2-5/*", "bytes 5-2/10", "bytes 2-10/10", "bytes 2-5", "items 2-5/10",
                       "bytes 2-5/10/1", nil] {
            XCTAssertNil(HelperAPI.contentRange(header), header ?? "nil")
        }
    }
}
