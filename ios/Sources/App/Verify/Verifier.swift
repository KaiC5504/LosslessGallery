import AVFoundation
import Foundation
import GalleryCore

enum VerifyError: LocalizedError {
    case originalUnreadable(String)
    case audioUnreadable(String)
    case interrupted
    case unexpectedPixelFormat(OSType)

    var errorDescription: String? {
        switch self {
        case .originalUnreadable(let detail):
            return "The original could not be read to check the converted video (\(detail))."
        case .audioUnreadable(let detail):
            return "An audio track could not be read to check the converted video (\(detail))."
        case .interrupted:
            return "Checking the converted video was interrupted. Keep the app open until it finishes."
        case .unexpectedPixelFormat(let format):
            return "The decoder returned \(TrackInventory.fourCharacterCode(format)) frames instead of "
                + "the format asked for, so the converted video could not be checked."
        }
    }

    /// Leaving the app stops the hardware decoder, which says nothing about either file.
    static func isInterruption(_ error: Error?) -> Bool {
        guard let error else { return false }
        let nsError = error as NSError
        let codes: Set<Int> = [AVError.Code.operationInterrupted.rawValue,
                               AVError.Code.mediaServicesWereReset.rawValue]
        if nsError.domain == AVFoundationErrorDomain, codes.contains(nsError.code) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isInterruption(underlying)
        }
        return false
    }

    /// Why reading the original stopped before its end.
    static func originalStopped(_ reader: AVAssetReader) -> Error {
        if reader.status == .cancelled {
            return CancellationError()
        }
        if isInterruption(reader.error) {
            return VerifyError.interrupted
        }
        return VerifyError.originalUnreadable(reader.error?.localizedDescription ?? "decoding stopped early")
    }
}

/// Proves on the phone that a converted file is a faithful copy of the original, whoever
/// converted it. A pass can lead to the original being deleted, so whatever cannot be checked
/// fails.
final class Verifier: Sendable {
    init() {}

    /// Throws when the original cannot be read, the check is interrupted or cancelled, or the
    /// decoder hands back frames in a format other than the one asked for. Anything else wrong
    /// with `result` comes back as a record that did not pass.
    func verify(original: AVAsset, result: URL, helper: RemoteJobStatus?, encoder: String,
                policy: VerificationPolicy) async throws -> VerificationRecord {
        let converted = AVURLAsset(url: result, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        // Taken before the original is first read: the Delete screen compares it with the asset's
        // modification date, and an edit made while the check runs must count as after it.
        let startedAt = Date()

        let originalAudio = try await AudioHasher.tracks(of: original)
        let convertedAudio = try? await AudioHasher.tracks(of: converted)
        try Task.checkCancellation()
        // Unreadable audio keeps its real track count, so it reads "audio tracks differ" or
        // "audio differs"; -1 when not even the tracks can be listed.
        let convertedAudioTracks: Int
        if let convertedAudio {
            convertedAudioTracks = convertedAudio.count
        } else {
            convertedAudioTracks = (try? await converted.loadTracks(withMediaType: .audio).count) ?? -1
            try Task.checkCancellation()
        }
        let audioHashesEqual = convertedAudio.map { $0.map(\.sha256) } == originalAudio.map(\.sha256)
        let audioTimingDelta = convertedAudio.map { AudioHasher.maxTimingDelta(originalAudio, $0) } ?? .infinity

        let frames = try await FramePairReader.measure(reference: original, result: converted,
                                                      sampleEvery: policy.sampleEvery,
                                                      timestampTolerance: policy.timestampToleranceSeconds)

        let measurements = VerificationMeasurements(
            decodeCompleted: frames.decodeCompleted,
            referenceFrameCount: frames.referenceFrameCount,
            resultFrameCount: frames.resultFrameCount,
            maxTimestampDelta: frames.maxTimestampDelta,
            referenceAudioTracks: originalAudio.count,
            resultAudioTracks: convertedAudioTracks,
            audioHashesEqual: audioHashesEqual,
            maxAudioTimingDelta: audioTimingDelta,
            ssimSamples: frames.ssimSamples,
            chromaSamples: frames.chromaSamples,
            timestampMisses: frames.timestampMisses,
            pcMetTarget: helper?.metTarget == true)
        let minimums = policy.ssimMinimums(pcMetTarget: measurements.pcMetTarget)

        let chroma = frames.chromaSamples
        let chromaMeasured = !chroma.isEmpty && chroma.count == frames.ssimSamples.count
            && chroma.allSatisfy(\.isFinite)
        let chromaMean = chromaMeasured ? chroma.reduce(0, +) / Double(chroma.count) : nil
        let chromaWorst = chromaMeasured ? chroma.max() : nil

        let frameCountMatches = frames.decodeCompleted && frames.referenceFrameCount == frames.resultFrameCount
        let timestampsMatch = frames.decodeCompleted
            && frames.maxTimestampDelta <= policy.timestampToleranceSeconds
        let audioIdentical = convertedAudioTracks == originalAudio.count && audioHashesEqual
            && audioTimingDelta <= policy.timestampToleranceSeconds
        let fieldsPass = frameCountMatches && timestampsMatch && audioIdentical
            && measurements.ssimMean >= minimums.mean && measurements.ssimWorst >= minimums.worst
            && (chromaMean.map { $0 <= policy.chromaMeanMax } ?? false)
            && (chromaWorst.map { $0 <= policy.chromaWorstMax } ?? false)

        let failure = Self.failureReason(measurements, mismatch: frames.mismatch, fieldsPass: fieldsPass,
                                         policy: policy)
        return VerificationRecord(
            verifiedAt: startedAt,
            decodedFrameCount: frames.resultFrameCount,
            frameCountMatches: frameCountMatches,
            timestampsMatch: timestampsMatch,
            audioIdentical: audioIdentical,
            ssimMean: measurements.ssimMean,
            ssimWorst: measurements.ssimWorst,
            ssimMeanThreshold: minimums.mean,
            ssimWorstThreshold: minimums.worst,
            helperVMAFMean: helper?.vmafMean,
            helperVMAFWorst1Percent: helper?.vmafP1,
            encoder: encoder,
            passed: failure == nil,
            failureReason: failure,
            chromaMean: chromaMean,
            chromaWorst: chromaWorst)
    }

    /// VerificationVerdict owns the shared checks, their order and their wording. The frame pass
    /// adds differences the samples cannot score, and a pass must also agree with the record's
    /// own fields.
    private static func failureReason(_ measurements: VerificationMeasurements, mismatch: String?,
                                      fieldsPass: Bool, policy: VerificationPolicy) -> String? {
        // Quality and colour are checked last, so perfect scores leave only the checks before them.
        var unscored = measurements
        unscored.ssimSamples = [1]
        unscored.chromaSamples = [0]
        let structure = VerificationVerdict.evaluate(unscored, policy: policy)
        if !structure.passed {
            return structure.reason ?? "verification failed"
        }
        if let mismatch {
            return mismatch
        }
        let verdict = VerificationVerdict.evaluate(measurements, policy: policy)
        if !verdict.passed {
            return verdict.reason ?? "verification failed"
        }
        if !fieldsPass {
            return "verification checks disagree"
        }
        return nil
    }
}

extension Verifier {
    /// AVAssetReader blocks its caller for every sample and a pass over a long video takes
    /// minutes, so the loop gets a thread of its own instead of one of Swift's few cooperative
    /// threads. Task cancellation reaches it as a flag the loop polls.
    final class ReadLoop: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        private init() {}

        static func run<T>(_ body: @escaping (ReadLoop) throws -> T) async throws -> T {
            let loop = ReadLoop()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(with: Result(catching: { try body(loop) }))
                    }
                }
            } onCancel: {
                loop.cancel()
            }
        }

        func checkCancellation() throws {
            lock.lock()
            let cancelled = self.cancelled
            lock.unlock()
            if cancelled {
                throw CancellationError()
            }
        }

        private func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }
}
