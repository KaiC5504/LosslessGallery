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
        maxAudioTimingDelta: Double = 0,
        ssimSamples: [Double]? = nil,
        chromaSamples: [Double]? = nil
    ) -> VerificationMeasurements {
        let ssim = ssimSamples ?? [Double](repeating: policy.ssimMeanMin + 0.01, count: 5)
        return VerificationMeasurements(
            decodeCompleted: decodeCompleted,
            referenceFrameCount: referenceFrames,
            resultFrameCount: resultFrames,
            maxTimestampDelta: maxTimestampDelta,
            referenceAudioTracks: referenceAudio,
            resultAudioTracks: resultAudio,
            audioHashesEqual: audioHashesEqual,
            maxAudioTimingDelta: maxAudioTimingDelta,
            ssimSamples: ssim,
            chromaSamples: chromaSamples ?? [Double](repeating: policy.chromaMeanMax / 4, count: ssim.count)
        )
    }

    private func verdict(_ m: VerificationMeasurements) -> (passed: Bool, reason: String?) {
        VerificationVerdict.evaluate(m, policy: policy)
    }

    private func f4(_ value: Double) -> String { String(format: "%.4f", value) }
    private func f2(_ value: Double) -> String { String(format: "%.2f", value) }
    private func g(_ value: Double) -> String { String(format: "%g", value) }

    private var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    func testDefaultsArePinnedToTheCalibration() {
        XCTAssertEqual(policy.ssimMeanMin, 0.984)
        XCTAssertEqual(policy.ssimWorstMin, 0.975)
    }

    func testDamageDefaultsSitBelowTheHardFootageThePCBroughtToItsTarget() {
        // docs/ssim-calibration.md: 0.9735 / 0.9651 and 0.9852 / 0.9625 on the two videos measured.
        XCTAssertEqual(policy.damageSsimMeanMin, 0.96)
        XCTAssertEqual(policy.damageSsimWorstMin, 0.93)
        XCTAssertLessThan(policy.damageSsimMeanMin, policy.ssimMeanMin)
        XCTAssertLessThan(policy.damageSsimWorstMin, policy.ssimWorstMin)
    }

    func testAResultThePCBroughtToItsTargetIsOnlyCheckedForDamage() {
        var m = measurements(ssimSamples: [0.9852, 0.9625, 0.9839])
        XCTAssertEqual(verdict(m).reason, "quality below threshold (mean 0.9772 < 0.984)")
        m.pcMetTarget = true
        XCTAssertTrue(verdict(m).passed)
    }

    func testDamageStillFailsAResultThePCBroughtToItsTarget() {
        var m = measurements(ssimSamples: [0.99, 0.99, 0.92])
        m.pcMetTarget = true
        XCTAssertEqual(verdict(m).reason, "quality below threshold (worst 0.9200 < 0.93)")
        m.ssimSamples = [0.95, 0.95, 0.95]
        XCTAssertEqual(verdict(m).reason, "quality below threshold (mean 0.9500 < 0.96)")
    }

    func testPoliciesSavedBeforeTheDamageBoundsDecodeWithTheDefaults() throws {
        let saved = Data("""
            {"ssimMeanMin":0.99,"ssimWorstMin":0.98,"timestampToleranceSeconds":0.001,"sampleEvery":15,            "chromaMeanMax":6.6,"chromaWorstMax":10.3}
            """.utf8)
        let decoded = try JSONDecoder().decode(VerificationPolicy.self, from: saved)
        XCTAssertEqual(decoded.ssimMeanMin, 0.99)
        XCTAssertEqual(decoded.damageSsimMeanMin, 0.96)
        XCTAssertEqual(decoded.damageSsimWorstMin, 0.93)
        XCTAssertEqual(try JSONDecoder().decode(VerificationPolicy.self, from: JSONEncoder().encode(decoded)), decoded)
    }

    func testDefaultsAreOrderedAndInRange() {
        XCTAssertGreaterThan(policy.ssimMeanMin, policy.ssimWorstMin)
        XCTAssertLessThan(policy.ssimMeanMin, 1)
        XCTAssertGreaterThan(policy.ssimWorstMin, 0.5)
        XCTAssertEqual(policy.timestampToleranceSeconds, 0.001)
        XCTAssertEqual(policy.sampleEvery, 15)
    }

    func testChromaDefaultsArePinnedToTheCalibration() {
        XCTAssertEqual(policy.chromaMeanMax, 6.6)
        XCTAssertEqual(policy.chromaWorstMax, 10.3)
    }

    func testChromaDefaultsAreSane() {
        XCTAssertGreaterThan(policy.chromaMeanMax, 0)
        XCTAssertGreaterThanOrEqual(policy.chromaWorstMax, policy.chromaMeanMax)
    }

    func testPolicyRoundTripsThroughJSON() throws {
        var custom = VerificationPolicy()
        custom.ssimMeanMin = 0.97
        custom.ssimWorstMin = 0.95
        custom.chromaMeanMax = 1.5
        custom.chromaWorstMax = 3.5
        let decoded = try JSONDecoder().decode(VerificationPolicy.self, from: JSONEncoder().encode(custom))
        XCTAssertEqual(decoded, custom)
    }

    func testPolicyDecodesJSONStoredBeforeTheChromaBounds() throws {
        let old = #"{"ssimMeanMin":0.97,"ssimWorstMin":0.95,"timestampToleranceSeconds":0.002,"sampleEvery":30}"#
        let decoded = try JSONDecoder().decode(VerificationPolicy.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.ssimMeanMin, 0.97)
        XCTAssertEqual(decoded.ssimWorstMin, 0.95)
        XCTAssertEqual(decoded.timestampToleranceSeconds, 0.002)
        XCTAssertEqual(decoded.sampleEvery, 30)
        XCTAssertEqual(decoded.chromaMeanMax, policy.chromaMeanMax)
        XCTAssertEqual(decoded.chromaWorstMax, policy.chromaWorstMax)
    }

    func testRecordDecodesJSONStoredBeforeTheChromaFields() throws {
        let record = Fixtures.verification()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(record)) as? [String: Any])
        object.removeValue(forKey: "chromaMean")
        object.removeValue(forKey: "chromaWorst")
        let decoded = try decoder.decode(VerificationRecord.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.chromaMean)
        XCTAssertNil(decoded.chromaWorst)
        XCTAssertEqual(decoded.ssimMean, record.ssimMean)
    }

    func testRecordRoundTripsChromaFields() throws {
        var record = Fixtures.verification()
        record.chromaMean = 0.4
        record.chromaWorst = 0.9
        let decoded = try decoder.decode(VerificationRecord.self, from: encoder.encode(record))
        XCTAssertEqual(decoded, record)
    }

    func testRecordInitTakesTheChromaFieldsLast() {
        let record = VerificationRecord(
            verifiedAt: Date(timeIntervalSince1970: 0), decodedFrameCount: 1, frameCountMatches: true,
            timestampsMatch: true, audioIdentical: true, ssimMean: 1, ssimWorst: 1, ssimMeanThreshold: 0.9,
            ssimWorstThreshold: 0.9, encoder: "x", passed: true, chromaMean: 0.25, chromaWorst: 0.75)
        XCTAssertEqual(record.chromaMean, 0.25)
        XCTAssertEqual(record.chromaWorst, 0.75)
        XCTAssertNil(Fixtures.verification().chromaMean)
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

    func testWorstSampleExactlyAtTheThresholdPasses() {
        let samples = [Double](repeating: 1.0, count: 9) + [policy.ssimWorstMin]
        XCTAssertTrue(verdict(measurements(ssimSamples: samples)).passed)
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

    func testTimestampFailureNamesTheFramesThatMissed() {
        var misses = TimestampMisses()
        misses.note(.init(frame: 3, referenceSeconds: 0.04, resultSeconds: 0.033333,
                          referenceTimescale: 1_000_000, resultTimescale: 600))
        misses.note(.init(frame: 9000, referenceSeconds: 300.0083, resultSeconds: 300,
                          referenceTimescale: 1_000_000, resultTimescale: 600))
        misses.note(.init(frame: 9001, referenceSeconds: 300.04, resultSeconds: 300.0383,
                          referenceTimescale: 1_000_000, resultTimescale: 600))
        var m = measurements(maxTimestampDelta: 0.0083)
        m.timestampMisses = misses
        XCTAssertEqual(verdict(m).reason,
                       "timestamps differ by 8.3 ms (3 of 11067 frames, first frame 3 at 0.040000 s vs 0.033333 s, "
                           + "worst frame 9000 at 300.008300 s vs 300.000000 s, time scales 1000000 vs 600)")
    }

    func testASingleMissIsNotNamedTwice() {
        var misses = TimestampMisses()
        misses.note(.init(frame: 1, referenceSeconds: 0, resultSeconds: 0.02,
                          referenceTimescale: 600, resultTimescale: 600))
        var m = measurements(maxTimestampDelta: 0.02)
        m.timestampMisses = misses
        XCTAssertEqual(verdict(m).reason,
                       "timestamps differ by 20.0 ms (1 of 11067 frames, first frame 1 at 0.000000 s vs 0.020000 s, "
                           + "time scales 600 vs 600)")
    }

    func testTimestampFailureSaysWhetherTheFilesStoreTheSameTimes() {
        var misses = TimestampMisses()
        misses.note(.init(frame: 2, referenceSeconds: 0.02, resultSeconds: 0.016683,
                          referenceTimescale: 1_000_000, resultTimescale: 60_000))
        misses.storedDelta = 0
        var m = measurements(maxTimestampDelta: 0.0033)
        m.timestampMisses = misses
        XCTAssertEqual(verdict(m).reason,
                       "timestamps differ by 3.3 ms (1 of 11067 frames, first frame 2 at 0.020000 s vs 0.016683 s, "
                           + "time scales 1000000 vs 60000, stored times differ by 0.000 ms)")
    }

    func testStoredFrameTimesAreComparedInPresentationOrder() {
        XCTAssertEqual(StoredFrameTimes.largestDifference([0, 0.04, 0.02], [0, 0.02, 0.0417]) ?? -1, 0.0017,
                       accuracy: 1e-9)
        XCTAssertEqual(StoredFrameTimes.largestDifference([0, 0.02], [0, 0.02]), 0)
    }

    func testStoredFrameTimesOfDifferentCountsAreNotCompared() {
        XCTAssertNil(StoredFrameTimes.largestDifference([0, 0.02], [0]))
        XCTAssertNil(StoredFrameTimes.largestDifference([], []))
    }

    func testNegativeTimestampDeltaFailsLikeAPositiveOne() {
        XCTAssertEqual(verdict(measurements(maxTimestampDelta: -0.004)).reason, "timestamps differ by 4.0 ms")
    }

    func testNotANumberTimestampDeltaFails() {
        let result = verdict(measurements(maxTimestampDelta: .nan))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason?.hasPrefix("timestamps differ by"), true)
    }

    func testTimestampDriftWithinToleranceIsAllowed() {
        XCTAssertTrue(verdict(measurements(maxTimestampDelta: policy.timestampToleranceSeconds)).passed)
        XCTAssertTrue(verdict(measurements(maxTimestampDelta: -policy.timestampToleranceSeconds)).passed)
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

    func testAudioTimingBeyondToleranceFails() {
        let result = verdict(measurements(referenceAudio: 1, resultAudio: 1, maxAudioTimingDelta: 0.023))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "audio timing differs by 23.0 ms")
    }

    func testNegativeAudioTimingFailsLikeAPositiveOne() {
        XCTAssertEqual(verdict(measurements(maxAudioTimingDelta: -0.023)).reason, "audio timing differs by 23.0 ms")
    }

    func testNotFiniteAudioTimingFails() {
        for bad in [Double.nan, .infinity, -.infinity] {
            let result = verdict(measurements(maxAudioTimingDelta: bad))
            XCTAssertFalse(result.passed)
            XCTAssertEqual(result.reason?.hasPrefix("audio timing differs by"), true)
        }
    }

    func testAudioTimingWithinToleranceIsAllowed() {
        let m = measurements(referenceAudio: 1, resultAudio: 1, maxAudioTimingDelta: policy.timestampToleranceSeconds)
        XCTAssertTrue(verdict(m).passed)
    }

    func testLowMeanFailsWithTheMeasuredAndThresholdValues() {
        let low = policy.ssimMeanMin - 0.01
        let result = verdict(measurements(ssimSamples: [low, low, low]))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "quality below threshold (mean \(f4(low)) < \(g(policy.ssimMeanMin)))")
    }

    func testOneBadSampleFailsOnWorstWhenTheMeanIsFine() {
        let bad = policy.ssimWorstMin - 0.02
        let samples = [Double](repeating: 1.0, count: 49) + [bad]
        XCTAssertGreaterThanOrEqual(samples.reduce(0, +) / 50, policy.ssimMeanMin)
        let result = verdict(measurements(ssimSamples: samples))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "quality below threshold (worst \(f4(bad)) < \(g(policy.ssimWorstMin)))")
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

    func testInfiniteOrAboveOneSamplesAreNotMeasurements() {
        for bad in [Double.infinity, 2.0, 1.0000001, -Double.infinity] {
            let result = verdict(measurements(ssimSamples: [1.0, bad]))
            XCTAssertFalse(result.passed, "\(bad)")
            XCTAssertEqual(result.reason, "quality not measured", "\(bad)")
        }
    }

    func testChromaNotMeasuredWhenSamplesAreMissingOrUnusable() {
        let unusable: [[Double]] = [[], [0, .nan, 0, 0, 0], [0, .infinity, 0, 0, 0], [0, -1, 0, 0, 0], [0, 0]]
        for samples in unusable {
            let result = verdict(measurements(chromaSamples: samples))
            XCTAssertFalse(result.passed, "\(samples)")
            XCTAssertEqual(result.reason, "colour not measured", "\(samples)")
        }
    }

    func testChromaMeanAboveTheBoundFails() {
        let high = policy.chromaMeanMax * 1.5
        let result = verdict(measurements(chromaSamples: [Double](repeating: high, count: 5)))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "colour differs (mean \(f2(high)) > \(g(policy.chromaMeanMax)))")
    }

    func testOneBadChromaFrameFailsOnWorst() {
        let bad = policy.chromaWorstMax * 1.1
        let samples = [0, 0, 0, 0, bad]
        XCTAssertLessThanOrEqual(bad / 5, policy.chromaMeanMax)
        let result = verdict(measurements(chromaSamples: samples))
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.reason, "colour differs (worst \(f2(bad)) > \(g(policy.chromaWorstMax)))")
    }

    func testChromaExactlyAtTheBoundsPasses() {
        let m = measurements(ssimSamples: [1, 1], chromaSamples: [policy.chromaMeanMax, policy.chromaMeanMax])
        XCTAssertTrue(verdict(m).passed)
    }

    func testNotANumberChromaMeanBoundFailsClosed() {
        var broken = VerificationPolicy()
        broken.chromaMeanMax = .nan
        XCTAssertFalse(VerificationVerdict.evaluate(measurements(), policy: broken).passed)
    }

    func testQualityIsReportedBeforeColour() {
        let m = measurements(ssimSamples: [0.5], chromaSamples: [policy.chromaWorstMax * 10])
        XCTAssertTrue(verdict(m).reason?.hasPrefix("quality below threshold") == true)
    }

    func testDecodeFailureWinsOverEverythingElse() {
        let m = measurements(
            decodeCompleted: false, referenceFrames: 10, resultFrames: 5, maxTimestampDelta: 1,
            referenceAudio: 1, resultAudio: 0, audioHashesEqual: false, maxAudioTimingDelta: 1, ssimSamples: [0.1]
        )
        XCTAssertEqual(verdict(m).reason, "did not decode to the end")
    }

    func testChecksRunInTheDocumentedOrder() {
        var m = measurements(
            referenceFrames: 10, resultFrames: 5, maxTimestampDelta: 1,
            referenceAudio: 1, resultAudio: 0, audioHashesEqual: false, maxAudioTimingDelta: 0.5,
            ssimSamples: [0.1], chromaSamples: []
        )
        XCTAssertEqual(verdict(m).reason, "frame count differs (10 vs 5)")
        m.resultFrameCount = 10
        XCTAssertEqual(verdict(m).reason, "timestamps differ by 1000.0 ms")
        m.maxTimestampDelta = 0
        XCTAssertEqual(verdict(m).reason, "audio tracks differ")
        m.resultAudioTracks = 1
        XCTAssertEqual(verdict(m).reason, "audio differs")
        m.audioHashesEqual = true
        XCTAssertEqual(verdict(m).reason, "audio timing differs by 500.0 ms")
        m.maxAudioTimingDelta = 0
        XCTAssertTrue(verdict(m).reason?.hasPrefix("quality below threshold (mean ") == true)
        m.ssimSamples = [1.0]
        XCTAssertEqual(verdict(m).reason, "colour not measured")
        m.chromaSamples = [policy.chromaMeanMax * 2]
        XCTAssertEqual(verdict(m).reason,
                       "colour differs (mean \(f2(policy.chromaMeanMax * 2)) > \(g(policy.chromaMeanMax)))")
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

    func testSummaryStatisticsOfTheChromaSamples() {
        let m = measurements(ssimSamples: [1, 1, 1], chromaSamples: [0.5, 1.5, 1.0])
        XCTAssertEqual(m.chromaMean, 1.0, accuracy: 1e-12)
        XCTAssertEqual(m.chromaWorst, 1.5)
    }
}
