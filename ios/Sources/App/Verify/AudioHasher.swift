import AVFoundation
import CoreMedia
import Foundation
import GalleryCore

/// Audio is copied, never re-encoded, so a faithful copy carries every compressed sample of
/// every track byte for byte.
enum AudioHasher {
    /// One lowercase-hex SHA-256 per audio track, in track order, over the track's compressed
    /// sample bytes in order.
    static func hashes(of asset: AVAsset) async throws -> [String] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        if tracks.isEmpty {
            return []
        }
        return try await Verifier.ReadLoop.run { loop in
            try tracks.map { try AudioHasher.digest(of: $0, in: asset, loop: loop) }
        }
    }

    // One reader per track: outputs sharing a reader must be drained together or it stalls.
    private static func digest(of track: AVAssetTrack, in asset: AVAsset, loop: Verifier.ReadLoop) throws -> String {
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
        var more = true
        while more {
            try loop.checkCancellation()
            more = try autoreleasepool { () throws -> Bool in
                guard let sample = output.copyNextSampleBuffer() else { return false }
                if let block = CMSampleBufferGetDataBuffer(sample) {
                    let data = try bytes(of: block)
                    hasher.update(data)
                }
                return true
            }
        }
        guard reader.status == .completed else {
            if reader.status == .cancelled {
                throw CancellationError()
            }
            throw VerifyError.audioUnreadable(reader.error?.localizedDescription ?? "reading stopped early")
        }
        return hasher.finalizeHex()
    }

    /// A block buffer need not be contiguous, so it is copied out rather than read in place.
    private static func bytes(of block: CMBlockBuffer) throws -> Data {
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return Data() }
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
