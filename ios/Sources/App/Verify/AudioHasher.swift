import AVFoundation
import CoreMedia
import Foundation
import GalleryCore

/// Audio is copied, never re-encoded, so a faithful copy carries every compressed sample of
/// every track byte for byte, and in the same place against the video.
enum AudioHasher {
    struct Track {
        /// Lowercase-hex SHA-256 over the track's compressed sample bytes in order.
        var sha256: String
        /// Output presentation time of the first buffer, after edits and trims.
        var start: CMTime
        /// Output presentation time of the last buffer plus its duration.
        var end: CMTime
    }

    /// One entry per audio track, in track order.
    static func tracks(of asset: AVAsset) async throws -> [Track] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        if tracks.isEmpty {
            return []
        }
        return try await Verifier.ReadLoop.run { loop in
            try tracks.map { try AudioHasher.read(track: $0, in: asset, loop: loop) }
        }
    }

    /// The largest start or end difference over the tracks both have, in seconds. Infinite when
    /// a time is missing.
    static func maxTimingDelta(_ reference: [Track], _ result: [Track]) -> Double {
        var largest = 0.0
        for (expected, found) in zip(reference, result) {
            for (a, b) in [(expected.start, found.start), (expected.end, found.end)] {
                guard a.isNumeric, b.isNumeric else { return .infinity }
                let delta = abs(CMTimeGetSeconds(CMTimeSubtract(b, a)))
                guard delta.isFinite else { return .infinity }
                largest = max(largest, delta)
            }
        }
        return largest
    }

    // One reader per track: outputs sharing a reader must be drained together or it stalls.
    private static func read(track: AVAssetTrack, in asset: AVAsset, loop: Verifier.ReadLoop) throws -> Track {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw VerifyError.audioUnreadable(error.localizedDescription)
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw VerifyError.audioUnreadable("it cannot be read as stored")
        }
        reader.add(output)
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }
        guard reader.startReading() else {
            throw VerifyError.audioUnreadable(reader.error?.localizedDescription ?? "reading did not start")
        }

        var hasher = SHA256Stream()
        var start: CMTime?
        var end = CMTime.invalid
        var more = true
        while more {
            try loop.checkCancellation()
            more = try autoreleasepool { () throws -> Bool in
                guard let sample = output.copyNextSampleBuffer() else { return false }
                // Markers carry no samples and no bytes.
                guard CMSampleBufferGetNumSamples(sample) > 0 else { return true }
                guard let block = CMSampleBufferGetDataBuffer(sample) else {
                    throw VerifyError.audioUnreadable("a sample has no data")
                }
                let data = try bytes(of: block)
                hasher.update(data)
                let time = CMSampleBufferGetOutputPresentationTimeStamp(sample)
                if start == nil {
                    start = time
                }
                end = CMTimeAdd(time, CMSampleBufferGetOutputDuration(sample))
                return true
            }
        }
        guard reader.status == .completed else {
            if reader.status == .cancelled {
                throw CancellationError()
            }
            throw VerifyError.audioUnreadable(reader.error?.localizedDescription ?? "reading stopped early")
        }
        // An empty track would hash the same as any other empty track.
        guard let start else {
            throw VerifyError.audioUnreadable("the track has no samples")
        }
        return Track(sha256: hasher.finalizeHex(), start: start, end: end)
    }

    /// A block buffer need not be contiguous, so it is copied out rather than read in place.
    private static func bytes(of block: CMBlockBuffer) throws -> Data {
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else {
            throw VerifyError.audioUnreadable("a sample has no data")
        }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { buffer -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: buffer.baseAddress!)
        }
        guard status == 0 else {
            throw VerifyError.audioUnreadable("a sample could not be copied (\(status))")
        }
        return data
    }
}
