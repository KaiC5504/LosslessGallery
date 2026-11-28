import XCTest
import GalleryCore

final class VerificationTests: XCTestCase {
    private let policy = VerificationPolicy()

    private func measurements(
        decodeCompleted: Bool = true,
        referenceFrames: Int = 11_067,
        resultFrames: Int = 11_067,
        maxTimestampDelta: Double = 0,
        referenceAudio: Int = 0,
        resultAudio: Int = 0,
        audioHashesEqual: Bool = true,
        ssimSamples: [Double]? = nil
    ) -> VerificationMeasurements {
        VerificationMeasurements(
            decodeCompleted: decodeCompleted,
            referenceFrameCount: referenceFrames,
            resultFrameCount: resultFrames,
            maxTimestampDelta: maxTimestampDelta,
            referenceAudioTracks: referenceAudio,
            resultAudioTracks: resultAudio,
            audioHashesEqual: audioHashesEqual,
            ssimSamples: ssimSamples ?? [Double](repeating: policy.ssimMeanMin + 0.01, count: 5)
        )
    }

    private func verdict(_ m: VerificationMeasurements) -> (passed: Bool, reason: String?) {
        VerificationVerdict.evaluate(m, policy: policy)
    }

    func testDefaultsAreOrderedAndInRange() {
        XCTAssertGreaterThan(policy.ssimMeanMin, policy.ssimWorstMin)
        XCTAssertLessThan(policy.ssimMeanMin, 1)
        XCTAssertGreaterThan(policy.ssimWorstMin, 0.5)
        XCTAssertEqual(policy.timestampToleranceSeconds, 0.001)
        XCTAssertEqual(policy.sampleEvery, 15)
    }

    func testPolicyRoundTripsThroughJSON() throws {
        var custom = VerificationPolicy()
        custom.ssimMeanMin = 0.97
        custom.ssimWorstMin = 0.95
        let decoded = try JSONDecoder().decode(VerificationPolicy.self, from: JSONEncoder().encode(custom))
        XCTAssertEqual(decoded, custom)
    }

    func testAllGoodWithNoAudioPasses() {
        let result = verdict(measurements())
        XCTAssertTrue(result.passed)
        XCTAssertNil(result.reason)
    }

    func testAllGoodWithMatchingAudioPasses() {
        XCTAssertTrue(verdict(measurements(referenceAudio: 1, resultAudio: 1)).passed)
    }

    func testSamplesExactlyAtTheThresholdsPass() {
        let m = measurements(ssimSamples: [policy.ssimMeanMin, policy.ssimMeanMin])
        XCTAssertTrue(verdict(m).passed)
    }

    func testFrameCountMismatchNamesReferenceFirst() {
        let result = verdict(measurements(referenceFrames: 11_067, resultFrames: 11_060))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "frame count differs (11067 vs 11060)")
    }

    func testTimestampDriftBeyondToleranceFails() {
        let result = verdict(measurements(maxTimestampDelta: 0.004))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "timestamps differ by 4.0 ms")
    }

    func testTimestampDriftWithinToleranceIsAllowed() {
        XCTAssertTrue(verdict(measurements(maxTimestampDelta: policy.timestampToleranceSeconds)).passed)
    }

    func testDifferentAudioTrackCountFails() {
        let result = verdict(measurements(referenceAudio: 1, resultAudio: 0))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "audio tracks differ")
    }

    func testDifferentAudioBytesFail() {
        let result = verdict(measurements(referenceAudio: 1, resultAudio: 1, audioHashesEqual: false))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "audio differs")
    }

    func testAudioHashIsIgnoredWhenThereIsNoAudio() {
        XCTAssertTrue(verdict(measurements(audioHashesEqual: false)).passed)
    }

    func testLowMeanFailsWithTheMeasuredAndThresholdValues() {
        let low = policy.ssimMeanMin - 0.01
        let result = verdict(measurements(ssimSamples: [low, low, low]))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "quality below threshold (mean \(String(format: "%.4f", low)) < \(String(format: "%g", policy.ssimMeanMin)))")
    }

    func testOneBadSampleFailsOnWorstWhenTheMeanIsFine() {
        let bad = policy.ssimWorstMin - 0.02
        let samples = [Double](repeating: 1.0, count: 49) + [bad]
        XCTAssertGreaterThanOrEqual(samples.reduce(0, +) / 50, policy.ssimMeanMin)
        let result = verdict(measurements(ssimSamples: samples))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "quality below threshold (worst \(String(format: "%.4f", bad)) < \(String(format: "%g", policy.ssimWorstMin)))")
    }

    func testMeanIsReportedBeforeWorst() {
        let result = verdict(measurements(ssimSamples: [0.5, 0.5]))
        XCTAssertTrue(result.reason?.hasPrefix("quality below threshold (mean ") == true)
    }

    func testNoSamplesFailClosed() {
        let result = verdict(measurements(ssimSamples: []))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "quality not measured")
    }

    func testNotANumberSampleFailsClosed() {
        let result = verdict(measurements(ssimSamples: [1.0, .nan, 1.0]))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "quality not measured")
    }

    func testDecodeFailureWinsOverEverythingElse() {
        let m = measurements(
            decodeCompleted: false, referenceFrames: 10, resultFrames: 5, maxTimestampDelta: 1,
            referenceAudio: 1, resultAudio: 0, audioHashesEqual: false, ssimSamples: [0.1]
        )
        XCTAssertEqual(verdict(m).reason, "did not decode to the end")
    }

    func testChecksRunInTheDocumentedOrder() {
        var m = measurements(
            referenceFrames: 10, resultFrames: 5, maxTimestampDelta: 1,
            referenceAudio: 1, resultAudio: 0, audioHashesEqual: false, ssimSamples: [0.1]
        )
        XCTAssertEqual(verdict(m).reason, "frame count differs (10 vs 5)")
        m.resultFrameCount = 10
        XCTAssertEqual(verdict(m).reason, "timestamps differ by 1000.0 ms")
        m.maxTimestampDelta = 0
        XCTAssertEqual(verdict(m).reason, "audio tracks differ")
        m.resultAudioTracks = 1
        XCTAssertEqual(verdict(m).reason, "audio differs")
        m.audioHashesEqual = true
        XCTAssertTrue(verdict(m).reason?.hasPrefix("quality below threshold (mean ") == true)
    }

    func testCustomPolicyChangesTheOutcome() {
        var strict = VerificationPolicy()
        strict.ssimMeanMin = 0.999
        let m = measurements(ssimSamples: [0.995, 0.995])
        XCTAssertTrue(verdict(m).passed)
        XCTAssertFalse(VerificationVerdict.evaluate(m, policy: strict).passed)
    }

    func testSummaryStatisticsOfTheSamples() {
        let m = measurements(ssimSamples: [0.99, 0.97, 1.0])
        XCTAssertEqual(m.ssimMean, 0.98666666, accuracy: 1e-6)
        XCTAssertEqual(m.ssimWorst, 0.97)
    }
}
