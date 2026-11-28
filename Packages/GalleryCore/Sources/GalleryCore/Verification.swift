import Foundation

public struct VerificationPolicy: Codable, Equatable, Sendable {
    public var ssimMeanMin: Double = 0.984
    public var ssimWorstMin: Double = 0.975
    public var timestampToleranceSeconds: Double = 0.001
    /// Every Nth frame is compared, plus the first and the last.
    public var sampleEvery: Int = 15

    public init() {}
}

public struct VerificationMeasurements: Sendable {
    public var decodeCompleted: Bool
    public var referenceFrameCount: Int
    public var resultFrameCount: Int
    public var maxTimestampDelta: Double
    public var referenceAudioTracks: Int
    public var resultAudioTracks: Int
    public var audioHashesEqual: Bool
    public var ssimSamples: [Double]

    public init(
        decodeCompleted: Bool,
        referenceFrameCount: Int,
        resultFrameCount: Int,
        maxTimestampDelta: Double,
        referenceAudioTracks: Int,
        resultAudioTracks: Int,
        audioHashesEqual: Bool,
        ssimSamples: [Double]
    ) {
        self.decodeCompleted = decodeCompleted
        self.referenceFrameCount = referenceFrameCount
        self.resultFrameCount = resultFrameCount
        self.maxTimestampDelta = maxTimestampDelta
        self.referenceAudioTracks = referenceAudioTracks
        self.resultAudioTracks = resultAudioTracks
        self.audioHashesEqual = audioHashesEqual
        self.ssimSamples = ssimSamples
    }

    /// 0 when there are no samples.
    public var ssimMean: Double {
        ssimSamples.isEmpty ? 0 : ssimSamples.reduce(0, +) / Double(ssimSamples.count)
    }

    /// 0 when there are no samples.
    public var ssimWorst: Double {
        ssimSamples.min() ?? 0
    }
}

public enum VerificationVerdict {
    /// The first failed check names the reason, in the order the owner would want to read it.
    public static func evaluate(_ m: VerificationMeasurements,
                                policy: VerificationPolicy) -> (passed: Bool, reason: String?) {
        if !m.decodeCompleted {
            return (false, "did not decode to the end")
        }
        if m.referenceFrameCount != m.resultFrameCount {
            return (false, "frame count differs (\(m.referenceFrameCount) vs \(m.resultFrameCount))")
        }
        // Negated so a NaN delta fails instead of slipping through.
        if !(m.maxTimestampDelta <= policy.timestampToleranceSeconds) {
            return (false, String(format: "timestamps differ by %.1f ms", m.maxTimestampDelta * 1000))
        }
        if m.referenceAudioTracks != m.resultAudioTracks {
            return (false, "audio tracks differ")
        }
        if m.referenceAudioTracks > 0 && !m.audioHashesEqual {
            return (false, "audio differs")
        }
        if m.ssimSamples.isEmpty || m.ssimSamples.contains(where: \.isNaN) {
            return (false, "quality not measured")
        }
        let mean = m.ssimMean
        if mean < policy.ssimMeanMin {
            return (false, "quality below threshold (mean \(format(mean)) < \(threshold(policy.ssimMeanMin)))")
        }
        let worst = m.ssimWorst
        if worst < policy.ssimWorstMin {
            return (false, "quality below threshold (worst \(format(worst)) < \(threshold(policy.ssimWorstMin)))")
        }
        return (true, nil)
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.4f", value)
    }

    private static func threshold(_ value: Double) -> String {
        String(format: "%g", value)
    }
}
