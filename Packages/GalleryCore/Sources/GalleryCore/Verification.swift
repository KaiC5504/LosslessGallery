import Foundation

public struct VerificationPolicy: Codable, Equatable, Sendable {
    public var ssimMeanMin: Double = 0.984
    public var ssimWorstMin: Double = 0.975
    public var timestampToleranceSeconds: Double = 0.001
    /// Every Nth frame is compared, plus the first and the last.
    public var sampleEvery: Int = 15
    /// Mean absolute CbCr difference in 10-bit code values; see `docs/ssim-calibration.md`.
    public var chromaMeanMax: Double = 6.6
    public var chromaWorstMax: Double = 10.3
    /// What a result must still reach once the PC has scored it and found it on target. SSIM reads
    /// lower on noisy or fast footage at the same quality, so there it only looks for damage; see
    /// `docs/ssim-calibration.md`.
    public var damageSsimMeanMin: Double = 0.96
    public var damageSsimWorstMin: Double = 0.93

    public init() {}

    public func ssimMinimums(pcMetTarget: Bool) -> (mean: Double, worst: Double) {
        pcMetTarget ? (damageSsimMeanMin, damageSsimWorstMin) : (ssimMeanMin, ssimWorstMin)
    }

    private enum CodingKeys: String, CodingKey {
        case ssimMeanMin, ssimWorstMin, timestampToleranceSeconds, sampleEvery, chromaMeanMax, chromaWorstMax
        case damageSsimMeanMin, damageSsimWorstMin
    }

    /// Policies saved before a bound existed still decode, with its default.
    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ssimMeanMin = try container.decode(Double.self, forKey: .ssimMeanMin)
        ssimWorstMin = try container.decode(Double.self, forKey: .ssimWorstMin)
        timestampToleranceSeconds = try container.decode(Double.self, forKey: .timestampToleranceSeconds)
        sampleEvery = try container.decode(Int.self, forKey: .sampleEvery)
        chromaMeanMax = try container.decodeIfPresent(Double.self, forKey: .chromaMeanMax) ?? chromaMeanMax
        chromaWorstMax = try container.decodeIfPresent(Double.self, forKey: .chromaWorstMax) ?? chromaWorstMax
        damageSsimMeanMin = try container.decodeIfPresent(Double.self, forKey: .damageSsimMeanMin) ?? damageSsimMeanMin
        damageSsimWorstMin = try container.decodeIfPresent(Double.self, forKey: .damageSsimWorstMin)
            ?? damageSsimWorstMin
    }
}

/// The frame pairs whose times are further apart than the tolerance. The largest difference alone
/// does not say whether one frame is off or every one, nor which side rounds its times.
public struct TimestampMisses: Equatable, Sendable {
    public struct Pair: Equatable, Sendable {
        /// Counted from 1.
        public var frame: Int
        public var referenceSeconds: Double
        public var resultSeconds: Double
        public var referenceTimescale: Int
        public var resultTimescale: Int

        public init(frame: Int, referenceSeconds: Double, resultSeconds: Double, referenceTimescale: Int,
                    resultTimescale: Int) {
            self.frame = frame
            self.referenceSeconds = referenceSeconds
            self.resultSeconds = resultSeconds
            self.referenceTimescale = referenceTimescale
            self.resultTimescale = resultTimescale
        }

        var apart: Double { abs(resultSeconds - referenceSeconds) }

        var text: String {
            String(format: "frame %d at %.6f s vs %.6f s", frame, referenceSeconds, resultSeconds)
        }
    }

    public private(set) var count = 0
    public private(set) var first: Pair?
    public private(set) var worst: Pair?
    /// Seconds between the frame times the two files store, read without decoding: it tells a
    /// file with wrong times from a decoder that reports right ones differently. Nil when not read.
    public var storedDelta: Double?

    public init() {}

    public mutating func note(_ pair: Pair) {
        count += 1
        if first == nil { first = pair }
        if pair.apart > (worst?.apart ?? -1) { worst = pair }
    }

    public func summary(ofFrames total: Int) -> String? {
        guard let first, let worst else { return nil }
        var text = "\(count) of \(total) frames, first \(first.text)"
        if worst != first {
            text += ", worst \(worst.text)"
        }
        text += ", time scales \(first.referenceTimescale) vs \(first.resultTimescale)"
        if let storedDelta {
            text += String(format: ", stored times differ by %.3f ms", storedDelta * 1000)
        }
        return text
    }
}

public enum StoredFrameTimes {
    /// The largest difference once both are in presentation order; nil when there are no frames
    /// or the counts differ.
    public static func largestDifference(_ reference: [Double], _ result: [Double]) -> Double? {
        guard !reference.isEmpty, reference.count == result.count else { return nil }
        return zip(reference.sorted(), result.sorted()).map { abs($0 - $1) }.max()
    }
}

public struct VerificationMeasurements: Sendable {
    public var decodeCompleted: Bool
    public var referenceFrameCount: Int
    public var resultFrameCount: Int
    public var maxTimestampDelta: Double
    public var referenceAudioTracks: Int
    public var resultAudioTracks: Int
    public var audioHashesEqual: Bool
    /// Seconds; the largest start or end difference over all audio tracks, 0 with no audio.
    public var maxAudioTimingDelta: Double
    public var ssimSamples: [Double]
    /// One per scored frame pair, the same pairs as `ssimSamples`.
    public var chromaSamples: [Double]
    public var timestampMisses: TimestampMisses
    /// The PC scored the result against the preset's quality target and it reached it. False for
    /// a video converted on the phone and for a PC result that missed or was not scored.
    public var pcMetTarget: Bool

    public init(
        decodeCompleted: Bool,
        referenceFrameCount: Int,
        resultFrameCount: Int,
        maxTimestampDelta: Double,
        referenceAudioTracks: Int,
        resultAudioTracks: Int,
        audioHashesEqual: Bool,
        maxAudioTimingDelta: Double,
        ssimSamples: [Double],
        chromaSamples: [Double],
        timestampMisses: TimestampMisses = TimestampMisses(),
        pcMetTarget: Bool = false
    ) {
        self.decodeCompleted = decodeCompleted
        self.referenceFrameCount = referenceFrameCount
        self.resultFrameCount = resultFrameCount
        self.maxTimestampDelta = maxTimestampDelta
        self.referenceAudioTracks = referenceAudioTracks
        self.resultAudioTracks = resultAudioTracks
        self.audioHashesEqual = audioHashesEqual
        self.maxAudioTimingDelta = maxAudioTimingDelta
        self.ssimSamples = ssimSamples
        self.chromaSamples = chromaSamples
        self.timestampMisses = timestampMisses
        self.pcMetTarget = pcMetTarget
    }

    /// 0 when there are no samples.
    public var ssimMean: Double {
        ssimSamples.isEmpty ? 0 : ssimSamples.reduce(0, +) / Double(ssimSamples.count)
    }

    /// 0 when there are no samples.
    public var ssimWorst: Double {
        ssimSamples.min() ?? 0
    }

    /// 0 when there are no samples.
    public var chromaMean: Double {
        chromaSamples.isEmpty ? 0 : chromaSamples.reduce(0, +) / Double(chromaSamples.count)
    }

    /// The largest difference; 0 when there are no samples.
    public var chromaWorst: Double {
        chromaSamples.max() ?? 0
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
        // Every comparison below is written so a NaN fails it.
        if !(abs(m.maxTimestampDelta) <= policy.timestampToleranceSeconds) {
            let reason = String(format: "timestamps differ by %.1f ms", abs(m.maxTimestampDelta) * 1000)
            let detail = m.timestampMisses.summary(ofFrames: m.referenceFrameCount)
            return (false, detail.map { "\(reason) (\($0))" } ?? reason)
        }
        if m.referenceAudioTracks != m.resultAudioTracks {
            return (false, "audio tracks differ")
        }
        if m.referenceAudioTracks > 0 && !m.audioHashesEqual {
            return (false, "audio differs")
        }
        if !(abs(m.maxAudioTimingDelta) <= policy.timestampToleranceSeconds) {
            return (false, String(format: "audio timing differs by %.1f ms", abs(m.maxAudioTimingDelta) * 1000))
        }
        if m.ssimSamples.isEmpty || m.ssimSamples.contains(where: { !$0.isFinite || $0 > 1 }) {
            return (false, "quality not measured")
        }
        let minimums = policy.ssimMinimums(pcMetTarget: m.pcMetTarget)
        let mean = m.ssimMean
        if !(mean >= minimums.mean) {
            return (false, "quality below threshold (mean \(format(mean)) < \(threshold(minimums.mean)))")
        }
        let worst = m.ssimWorst
        if !(worst >= minimums.worst) {
            return (false, "quality below threshold (worst \(format(worst)) < \(threshold(minimums.worst)))")
        }
        if m.chromaSamples.count != m.ssimSamples.count || m.chromaSamples.contains(where: { !$0.isFinite || $0 < 0 }) {
            return (false, "colour not measured")
        }
        let chromaMean = m.chromaMean
        if !(chromaMean <= policy.chromaMeanMax) {
            return (false, "colour differs (mean \(chromaFormat(chromaMean)) > \(threshold(policy.chromaMeanMax)))")
        }
        let chromaWorst = m.chromaWorst
        if !(chromaWorst <= policy.chromaWorstMax) {
            return (false, "colour differs (worst \(chromaFormat(chromaWorst)) > \(threshold(policy.chromaWorstMax)))")
        }
        return (true, nil)
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.4f", value)
    }

    private static func chromaFormat(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private static func threshold(_ value: Double) -> String {
        String(format: "%g", value)
    }
}

public enum ChromaDifference {
    /// Mean absolute difference of two interleaved CbCr planes, in 10-bit code values.
    /// `.infinity` when the buffers are empty or differ in size.
    public static func mean(reference: [UInt16], distorted: [UInt16]) -> Double {
        guard !reference.isEmpty, reference.count == distorted.count else { return .infinity }
        var total = 0
        reference.withUnsafeBufferPointer { ref in
            distorted.withUnsafeBufferPointer { dis in
                for index in 0..<ref.count {
                    total += abs(Int(ref[index]) - Int(dis[index]))
                }
            }
        }
        return Double(total) / Double(reference.count)
    }
}
