import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import GalleryCore

struct FramePairMeasurements {
    var decodeCompleted: Bool
    var referenceFrameCount: Int
    var resultFrameCount: Int
    var maxTimestampDelta: Double
    var ssimSamples: [Double]
    /// A difference SSIM cannot score, such as a turned or resized picture. Any value fails.
    var mismatch: String?

    static let undecodable = FramePairMeasurements(
        decodeCompleted: false, referenceFrameCount: 0, resultFrameCount: 0,
        maxTimestampDelta: 0, ssimSamples: [], mismatch: nil)
}

/// Decodes the original and the converted video in lockstep and compares them frame by frame in
/// decoder output order. Both are decoded to the same 10-bit format, whatever their codec and bit
/// depth, so SSIM compares like with like.
enum FramePairReader {
    static let pixelFormat: OSType = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange

    /// Throws for an original that cannot be read; a result that cannot be decoded to its end
    /// comes back with `decodeCompleted` false.
    static func measure(reference: AVAsset, result: AVAsset, sampleEvery: Int) async throws -> FramePairMeasurements {
        let referenceTracks = try await reference.loadTracks(withMediaType: .video)
        guard let referenceTrack = referenceTracks.first else {
            throw VerifyError.originalUnreadable("it has no video track")
        }
        let (referenceTransform, referenceFormats) = try await referenceTrack.load(.preferredTransform,
                                                                                    .formatDescriptions)

        guard let resultTracks = try? await result.loadTracks(withMediaType: .video),
              let resultTrack = resultTracks.first,
              let resultProperties = try? await resultTrack.load(.preferredTransform, .formatDescriptions)
        else {
            try Task.checkCancellation()
            return .undecodable
        }

        let trackMismatch: String?
        if resultTracks.count != referenceTracks.count {
            trackMismatch = "video tracks differ (\(referenceTracks.count) vs \(resultTracks.count))"
        } else if !sameOrientation(referenceTransform, resultProperties.0) {
            trackMismatch = "rotation differs"
        } else {
            trackMismatch = colourDifference(referenceFormats.first, resultProperties.1.first)
        }

        var measurements = try await Verifier.ReadLoop.run { loop in
            try FramePairReader.decode(reference: reference, referenceTrack: referenceTrack,
                                       result: result, resultTrack: resultTrack,
                                       sampleEvery: sampleEvery, loop: loop)
        }
        if let trackMismatch {
            measurements.mismatch = trackMismatch
        }
        return measurements
    }

    private static func decode(reference: AVAsset, referenceTrack: AVAssetTrack, result: AVAsset,
                               resultTrack: AVAssetTrack, sampleEvery: Int,
                               loop: Verifier.ReadLoop) throws -> FramePairMeasurements {
        let settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]

        let referenceReader: AVAssetReader
        do {
            referenceReader = try AVAssetReader(asset: reference)
        } catch {
            throw VerifyError.originalUnreadable(error.localizedDescription)
        }
        let referenceOutput = AVAssetReaderTrackOutput(track: referenceTrack, outputSettings: settings)
        referenceOutput.alwaysCopiesSampleData = false
        guard referenceReader.canAdd(referenceOutput) else {
            throw VerifyError.originalUnreadable("it cannot be decoded to 10-bit frames")
        }
        referenceReader.add(referenceOutput)

        guard let resultReader = try? AVAssetReader(asset: result) else { return .undecodable }
        let resultOutput = AVAssetReaderTrackOutput(track: resultTrack, outputSettings: settings)
        resultOutput.alwaysCopiesSampleData = false
        guard resultReader.canAdd(resultOutput) else { return .undecodable }
        resultReader.add(resultOutput)

        defer {
            if referenceReader.status == .reading {
                referenceReader.cancelReading()
            }
            if resultReader.status == .reading {
                resultReader.cancelReading()
            }
        }
        guard referenceReader.startReading() else {
            throw VerifyError.originalStopped(referenceReader)
        }
        guard resultReader.startReading() else {
            if VerifyError.isInterruption(resultReader.error) {
                throw VerifyError.interrupted
            }
            return .undecodable
        }
        let pass = DecodePass(referenceReader: referenceReader, referenceOutput: referenceOutput,
                              resultReader: resultReader, resultOutput: resultOutput,
                              sampleEvery: sampleEvery)
        return try pass.run(loop: loop)
    }

    /// The translation only moves the turned picture back into view, and muxers write it
    /// differently, so only rotation and mirroring are compared.
    private static func sameOrientation(_ a: CGAffineTransform, _ b: CGAffineTransform) -> Bool {
        [a.a - b.a, a.b - b.b, a.c - b.c, a.d - b.d].allSatisfy { abs($0) < 0.001 }
    }

    /// Frames are compared as decoded, without colour conversion, so a lost or changed colour tag
    /// would pass SSIM and still look different, an HDR video most of all. Players read an
    /// untagged HD video as BT.709, so only that value may go missing. A wrong range does reach
    /// the decoded frames, but only as a contrast change SSIM barely penalises.
    private static func colourDifference(_ reference: CMFormatDescription?,
                                          _ result: CMFormatDescription?) -> String? {
        func isFullRange(_ format: CMFormatDescription?) -> Bool {
            guard let format else { return false }
            let value = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo)
            return (value as? Bool) ?? false
        }
        if isFullRange(reference) != isFullRange(result) {
            return isFullRange(reference) ? "colour range differs (full vs limited)"
                                          : "colour range differs (limited vs full)"
        }
        let tags: [(key: CFString, name: String, untagged: CFString)] = [
            (kCMFormatDescriptionExtension_ColorPrimaries, "colour primaries",
             kCMFormatDescriptionColorPrimaries_ITU_R_709_2),
            (kCMFormatDescriptionExtension_TransferFunction, "transfer function",
             kCMFormatDescriptionTransferFunction_ITU_R_709_2),
            (kCMFormatDescriptionExtension_YCbCrMatrix, "colour matrix",
             kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2),
        ]
        for tag in tags {
            guard let reference,
                  let wanted = CMFormatDescriptionGetExtension(reference, extensionKey: tag.key) as? String
            else { continue }
            let found = result.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: tag.key) } as? String
            if found == wanted || (found == nil && wanted == (tag.untagged as String)) {
                continue
            }
            return "\(tag.name) differs (\(wanted) vs \(found ?? "none"))"
        }
        return nil
    }
}

/// One lockstep pass. Besides the pair being read it holds at most the latest unscored pair, in
/// case that turns out to be the last frame, and one luma plane per side for SSIM.
private final class DecodePass {
    private let referenceReader: AVAssetReader
    private let referenceOutput: AVAssetReaderTrackOutput
    private let resultReader: AVAssetReader
    private let resultOutput: AVAssetReaderTrackOutput
    private let sampleEvery: Int

    private var measurements = FramePairMeasurements.undecodable
    private var referenceDone = false
    private var resultDone = false
    private var pairIndex = 0
    private var unscored: (reference: CVPixelBuffer, result: CVPixelBuffer)?
    private var referenceLuma: [UInt16] = []
    private var resultLuma: [UInt16] = []

    init(referenceReader: AVAssetReader, referenceOutput: AVAssetReaderTrackOutput,
         resultReader: AVAssetReader, resultOutput: AVAssetReaderTrackOutput, sampleEvery: Int) {
        self.referenceReader = referenceReader
        self.referenceOutput = referenceOutput
        self.resultReader = resultReader
        self.resultOutput = resultOutput
        self.sampleEvery = max(1, sampleEvery)
    }

    func run(loop: Verifier.ReadLoop) throws -> FramePairMeasurements {
        while !(referenceDone && resultDone) {
            try loop.checkCancellation()
            let resultIntact = try autoreleasepool { try step() }
            guard resultIntact else { return measurements }
        }
        if let last = unscored {
            unscored = nil
            try score(last.reference, last.result)
        }
        measurements.decodeCompleted = true
        return measurements
    }

    /// False once the result has stopped decoding before its end.
    private func step() throws -> Bool {
        var referenceFrame: CMSampleBuffer?
        if !referenceDone {
            referenceFrame = Self.nextFrame(of: referenceOutput)
            if referenceFrame == nil {
                referenceDone = true
                guard referenceReader.status == .completed else {
                    throw VerifyError.originalStopped(referenceReader)
                }
            } else {
                measurements.referenceFrameCount += 1
            }
        }
        var resultFrame: CMSampleBuffer?
        if !resultDone {
            resultFrame = Self.nextFrame(of: resultOutput)
            if resultFrame == nil {
                resultDone = true
                guard resultReader.status == .completed else {
                    if resultReader.status == .cancelled {
                        throw CancellationError()
                    }
                    if VerifyError.isInterruption(resultReader.error) {
                        throw VerifyError.interrupted
                    }
                    return false
                }
            } else {
                measurements.resultFrameCount += 1
            }
        }
        // Past the end of the shorter video the longer one is only counted.
        guard let referenceFrame, let resultFrame else { return true }
        return try compare(referenceFrame, resultFrame)
    }

    private func compare(_ referenceFrame: CMSampleBuffer, _ resultFrame: CMSampleBuffer) throws -> Bool {
        let index = pairIndex
        pairIndex += 1

        // A constant offset is a difference too: it is how a wrong start time or edit list shows.
        let referenceTime = CMSampleBufferGetPresentationTimeStamp(referenceFrame)
        let resultTime = CMSampleBufferGetPresentationTimeStamp(resultFrame)
        let delta = referenceTime.isNumeric && resultTime.isNumeric
            ? abs(CMTimeGetSeconds(CMTimeSubtract(resultTime, referenceTime))) : .nan
        if delta.isFinite {
            measurements.maxTimestampDelta = max(measurements.maxTimestampDelta, delta)
        } else {
            note("frame \(index + 1) has no usable timestamp")
        }

        guard let referenceImage = CMSampleBufferGetImageBuffer(referenceFrame) else {
            throw VerifyError.originalUnreadable("frame \(index + 1) did not decode")
        }
        guard let resultImage = CMSampleBufferGetImageBuffer(resultFrame) else {
            return false
        }
        let referenceWidth = CVPixelBufferGetWidth(referenceImage)
        let referenceHeight = CVPixelBufferGetHeight(referenceImage)
        let resultWidth = CVPixelBufferGetWidth(resultImage)
        let resultHeight = CVPixelBufferGetHeight(resultImage)
        guard referenceWidth == resultWidth, referenceHeight == resultHeight else {
            note("frame size differs (\(referenceWidth)×\(referenceHeight) vs \(resultWidth)×\(resultHeight))")
            unscored = nil
            return true
        }

        if index % sampleEvery == 0 {
            unscored = nil
            try score(referenceImage, resultImage)
        } else {
            unscored = (referenceImage, resultImage)
        }
        return true
    }

    private func score(_ referenceImage: CVPixelBuffer, _ resultImage: CVPixelBuffer) throws {
        let referenceSize = try Self.copyLuma(of: referenceImage, into: &referenceLuma)
        let resultSize = try Self.copyLuma(of: resultImage, into: &resultLuma)
        guard referenceSize.width == resultSize.width, referenceSize.height == resultSize.height else {
            note("frame size differs")
            return
        }
        let value = SSIM.mean(reference: referenceLuma, distorted: resultLuma,
                              width: referenceSize.width, height: referenceSize.height)
        measurements.ssimSamples.append(value.isFinite ? value : 0)
    }

    private func note(_ mismatch: String) {
        if measurements.mismatch == nil {
            measurements.mismatch = mismatch
        }
    }

    /// Skips buffers that carry no frame, such as markers.
    private static func nextFrame(of output: AVAssetReaderTrackOutput) -> CMSampleBuffer? {
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 {
                return sample
            }
        }
        return nil
    }

    /// The format keeps each 10-bit sample in the top bits of a little-endian 16-bit word, and a
    /// row can be longer than the picture is wide.
    private static func copyLuma(of image: CVPixelBuffer,
                                 into luma: inout [UInt16]) throws -> (width: Int, height: Int) {
        let format = CVPixelBufferGetPixelFormatType(image)
        guard format == FramePairReader.pixelFormat, CVPixelBufferGetPlaneCount(image) == 2 else {
            throw VerifyError.unexpectedPixelFormat(format)
        }
        guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else {
            throw VerifyError.unexpectedPixelFormat(format)
        }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }

        let width = CVPixelBufferGetWidthOfPlane(image, 0)
        let height = CVPixelBufferGetHeightOfPlane(image, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        guard width > 0, height > 0, bytesPerRow >= width * 2,
              let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)
        else {
            throw VerifyError.unexpectedPixelFormat(format)
        }
        if luma.count != width * height {
            luma = [UInt16](repeating: 0, count: width * height)
        }
        luma.withUnsafeMutableBufferPointer { destination in
            guard let target = destination.baseAddress else { return }
            for row in 0..<height {
                let source = (base + row * bytesPerRow).assumingMemoryBound(to: UInt16.self)
                let line = target + row * width
                for column in 0..<width {
                    line[column] = UInt16(littleEndian: source[column]) >> 6
                }
            }
        }
        return (width, height)
    }
}
