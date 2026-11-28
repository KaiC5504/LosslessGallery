import XCTest
import GalleryCore

final class JobTimesTests: XCTestCase {
    private func status(timings: String?) throws -> RemoteJobStatus {
        let extra = timings.map { #","timings":\#($0)"# } ?? ""
        return try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: Data("""
            {"state":"done","received":9,"progress":1.0,"result_size":2,"result_sha256":"ab","encoder":"x",\
            "error":null,"error_code":null\(extra)}
            """.utf8))
    }

    func testDecodesTheHelpersTimings() throws {
        let job = try status(timings: #"{"backup_s":3.5,"probe_s":12,"encode_s":[28.25,30],"score_s":[69,71.5]}"#)
        XCTAssertEqual(job.timings, StageTimings(backupSeconds: 3.5, probeSeconds: 12, encodeSeconds: [28.25, 30],
                                                 scoreSeconds: [69, 71.5]))
        XCTAssertEqual(job.timings?.totalSeconds, 3.5 + 12 + 28.25 + 30 + 69 + 71.5)
        XCTAssertEqual(job.state, "done")
    }

    func testTimingsWithNullsAndNoAttemptsYet() throws {
        let job = try status(timings: #"{"backup_s":null,"probe_s":null,"encode_s":[],"score_s":[]}"#)
        XCTAssertEqual(job.timings, StageTimings(backupSeconds: nil, probeSeconds: nil, encodeSeconds: [],
                                                 scoreSeconds: []))
        XCTAssertNil(job.timings?.totalSeconds)
        let partial = try status(timings: #"{"backup_s":2}"#)
        XCTAssertEqual(partial.timings, StageTimings(backupSeconds: 2, probeSeconds: nil, encodeSeconds: [],
                                                     scoreSeconds: []))
        XCTAssertEqual(partial.timings?.totalSeconds, 2)
    }

    func testAHelperWithoutTimingsStillDecodes() throws {
        let job = try status(timings: nil)
        XCTAssertNil(job.timings)
        XCTAssertEqual(job.resultSize, 2)
        XCTAssertNil(try status(timings: "null").timings)
    }

    func testJunkTimingsAreDroppedWithoutFailingTheStatus() throws {
        let junk = [
            #""soon""#,
            "42",
            "[1,2]",
            #"{"backup_s":"3"}"#,
            #"{"encode_s":3}"#,
            #"{"encode_s":["a"]}"#,
            #"{"score_s":[1,null]}"#,
            #"{"backup_s":-1}"#,
            #"{"encode_s":[5,-0.5]}"#,
        ]
        for timings in junk {
            let job = try status(timings: timings)
            XCTAssertNil(job.timings, timings)
            XCTAssertEqual(job.state, "done", timings)
            XCTAssertEqual(job.resultSize, 2, timings)
        }
    }

    func testTimingsRoundTripInTheHelpersShape() throws {
        let timings = StageTimings(backupSeconds: 1, probeSeconds: nil, encodeSeconds: [2], scoreSeconds: [3, 4])
        let data = try HelperAPI.makeEncoder().encode(timings)
        let text = String(decoding: data, as: UTF8.self)
        for key in ["\"backup_s\"", "\"encode_s\"", "\"score_s\""] {
            XCTAssertTrue(text.contains(key), text)
        }
        XCTAssertEqual(try HelperAPI.makeDecoder().decode(StageTimings.self, from: data), timings)
    }

    func testMergingAddsANewJobAsTheNewest() {
        let first = UUID()
        let second = UUID()
        var log = JobTimesLog.merging(JobTimes(sentSeconds: 5), for: first, into: [])
        log = JobTimesLog.merging(JobTimes(checkedSeconds: 7), for: second, into: log)
        XCTAssertEqual(log.map(\.id), [first, second])
        XCTAssertEqual(log[0].times, JobTimes(sentSeconds: 5))
    }

    func testMergingKeepsKnownTimesAndMovesTheJobToTheEnd() {
        let first = UUID()
        let second = UUID()
        var log = JobTimesLog.merging(JobTimes(sentSeconds: 5, pcSeconds: 60), for: first, into: [])
        log = JobTimesLog.merging(JobTimes(sentSeconds: 9), for: second, into: log)
        log = JobTimesLog.merging(JobTimes(pcSeconds: 70, broughtBackSeconds: 3), for: first, into: log)
        XCTAssertEqual(log.map(\.id), [second, first])
        XCTAssertEqual(log[1].times, JobTimes(sentSeconds: 5, pcSeconds: 70, broughtBackSeconds: 3))
    }

    func testTheLogKeepsTheNewestTwoHundred() {
        let ids = (0..<205).map { _ in UUID() }
        var log: [JobTimesLog.Entry] = []
        for id in ids {
            log = JobTimesLog.merging(JobTimes(sentSeconds: 1), for: id, into: log)
        }
        XCTAssertEqual(JobTimesLog.limit, 200)
        XCTAssertEqual(log.count, 200)
        XCTAssertEqual(log.map(\.id), Array(ids.suffix(200)))
        // Touching an old job keeps it.
        log = JobTimesLog.merging(JobTimes(checkedSeconds: 2), for: ids[5], into: log)
        log = JobTimesLog.merging(JobTimes(checkedSeconds: 2), for: UUID(), into: log)
        XCTAssertEqual(log.count, 200)
        XCTAssertTrue(log.contains { $0.id == ids[5] })
        XCTAssertFalse(log.contains { $0.id == ids[6] })
    }

    func testTheLimitCanBeSmaller() {
        var log: [JobTimesLog.Entry] = []
        for _ in 0..<5 {
            log = JobTimesLog.merging(JobTimes(sentSeconds: 1), for: UUID(), into: log, limit: 2)
        }
        XCTAssertEqual(log.count, 2)
    }

    func testTheLogRoundTripsAsJSON() throws {
        let log = JobTimesLog.merging(JobTimes(sentSeconds: 1.5, pcSeconds: nil, broughtBackSeconds: 2,
                                               checkedSeconds: 3), for: UUID(), into: [])
        let data = try JSONEncoder().encode(log)
        XCTAssertEqual(try JSONDecoder().decode([JobTimesLog.Entry].self, from: data), log)
    }

    func testCaptionNamesOnlyTheKnownStages() {
        XCTAssertEqual(JobTimes(sentSeconds: 32, pcSeconds: 130, broughtBackSeconds: 20, checkedSeconds: 45).caption,
                       "Sent 32 s · PC 2 min 10 s · Back 20 s · Checked 45 s")
        XCTAssertEqual(JobTimes(pcSeconds: 120, checkedSeconds: 3.4).caption, "PC 2 min · Checked 3 s")
        XCTAssertEqual(JobTimes(checkedSeconds: 0.2).caption, "Checked 1 s")
        XCTAssertEqual(JobTimes(sentSeconds: 3725).caption, "Sent 1 h 2 min")
        XCTAssertEqual(JobTimes(sentSeconds: 59.6).caption, "Sent 1 min")
        XCTAssertNil(JobTimes().caption)
    }
}
