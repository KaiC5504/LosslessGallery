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
    var timestampMisses = TimestampMisses()
    var ssimSamples: [Double]
    /// One per entry in `ssimSamples`, from the same frame pair.
    var chromaSamples: [Double]
    /// A difference the samples cannot score, such as a turned or resized picture. Any value fails.
    var mismatch: String?

    static let undecodable = FramePairMeasurements(
        decodeCompleted: false, referenceFrameCount: 0, resultFrameCount: 0,
        maxTimestampDelta: 0, ssimSamples: [], chromaSamples: [], mismatch: nil)
}

/// Decodes the original and the converted video in lockstep and compares them frame by frame in
/// decoder output order. Both are decoded to the same 10-bit format, whatever their codec and bit
/// depth, so luma SSIM and the chroma difference compare like with like.
enum FramePairReader {
    static let pixelFormat: OSType = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange

    /// Throws for an original that cannot be read, an interrupted or cancelled pass, or frames in
    /// a format other than the one asked for; a result that cannot be decoded to its end comes
    /// back with `decodeCompleted` false.
    static func measure(reference: AVAsset, result: AVAsset, sampleEvery: Int,
                        timestampTolerance: Double) async throws -> FramePairMeasurements {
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
                                       sampleEvery: sampleEvery, timestampTolerance: timestampTolerance,
                                       loop: loop)
        }
        if let trackMismatch {
            measurements.mismatch = trackMismatch
        }
        if measurements.timestampMisses.count > 0 {
            measurements.timestampMisses.storedDelta = try await Verifier.ReadLoop.run { loop -> Double? in
                guard let wanted = try storedTimes(of: reference, track: referenceTrack, loop: loop),
                      let found = try storedTimes(of: result, track: resultTrack, loop: loop)
                else { return nil }
                return StoredFrameTimes.largestDifference(wanted, found)
            }
        }
        return measurements
    }

    /// Frame times as the file stores them, in stored order, without decoding; nil when they
    /// cannot be read.
    private static func storedTimes(of asset: AVAsset, track: AVAssetTrack,
                                    loop: Verifier.ReadLoop) throws -> [Double]? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }
        var times: [Double] = []
        var untimed = false
        var more = true
        while more {
            try loop.checkCancellation()
            more = autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                for index in 0..<CMSampleBufferGetNumSamples(sample) {
                    var timing = CMSampleTimingInfo()
                    guard CMSampleBufferGetSampleTimingInfo(sample, at: index, timingInfoOut: &timing) == noErr,
                          timing.presentationTimeStamp.isNumeric
                    else {
                        untimed = true
                        return false
                    }
                    times.append(CMTimeGetSeconds(timing.presentationTimeStamp))
                }
                return true
            }
        }
        return !untimed && reader.status == .completed ? times : nil
    }

    private static func decode(reference: AVAsset, referenceTrack: AVAssetTrack, result: AVAsset,
                               resultTrack: AVAssetTrack, sampleEvery: Int, timestampTolerance: Double,
                               loop: Verifier.ReadLoop) throws -> FramePairMeasurements {
        // Without the wide-colour flag the reader may convert HDR and wide-gamut frames toward
        // BT.709, and both sides would be compared after that conversion.
        let settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                                       AVVideoAllowWideColorKey: true]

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
                              sampleEvery: sampleEvery, timestampTolerance: timestampTolerance)
        return try pass.run(loop: loop)
    }

    /// The translation only moves the turned picture back into view, and muxers write it
    /// differently, so only rotation and mirroring are compared.
    private static func sameOrientation(_ a: CGAffineTransform, _ b: CGAffineTransform) -> Bool {
        [a.a - b.a, a.b - b.b, a.c - b.c, a.d - b.d].allSatisfy { abs($0) < 0.001 }
    }

    /// Frames are compared as decoded, without colour conversion, so a lost, added or changed
    /// colour tag would pass the frame checks and still look different, an HDR video most of all.
    /// Players read an untagged HD video as BT.709, so a missing tag counts as that on both
    /// sides. A wrong range does reach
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
            let untagged = tag.untagged as String
            let wanted = reference.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: tag.key) } as? String
            let found = result.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: tag.key) } as? String
            if (wanted ?? untagged) != (found ?? untagged) {
                return "\(tag.name) differs (\(wanted ?? "none") vs \(found ?? "none"))"
            }
        }
        return nil
    }
}

/// One lockstep pass. Besides the pair being read it holds at most the latest unscored pair, in
/// case that turns out to be the last frame, and one copy of each plane per side for scoring.
private final class DecodePass {
    private let referenceReader: AVAssetReader
    private let referenceOutput: AVAssetReaderTrackOutput
    private let resultReader: AVAssetReader
    private let resultOutput: AVAssetReaderTrackOutput
    private let sampleEvery: Int
    private let timestampTolerance: Double

    private var measurements = FramePairMeasurements.undecodable
    private var referenceDone = false
    private var resultDone = false
    private var pairIndex = 0
    private var unscored: (reference: CVPixelBuffer, result: CVPixelBuffer)?
    private var referenceLuma: [UInt16] = []
    private var resultLuma: [UInt16] = []
    private var referenceChroma: [UInt16] = []
    private var resultChroma: [UInt16] = []

    init(referenceReader: AVAssetReader, referenceOutput: AVAssetReaderTrackOutput,
         resultReader: AVAssetReader, resultOutput: AVAssetReaderTrackOutput, sampleEvery: Int,
         timestampTolerance: Double) {
        self.referenceReader = referenceReader
        self.referenceOutput = referenceOutput
        self.resultReader = resultReader
        self.resultOutput = resultOutput
        self.sampleEvery = max(1, sampleEvery)
        self.timestampTolerance = timestampTolerance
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
            if delta > timestampTolerance {
                measurements.timestampMisses.note(.init(
                    frame: index + 1, referenceSeconds: CMTimeGetSeconds(referenceTime),
                    resultSeconds: CMTimeGetSeconds(resultTime), referenceTimescale: Int(referenceTime.timescale),
                    resultTimescale: Int(resultTime.timescale)))
            }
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

    /// Appends to both sample lists or to neither, so they stay pair for pair.
    private func score(_ referenceImage: CVPixelBuffer, _ resultImage: CVPixelBuffer) throws {
        let referenceSize = try Self.copyPlane(0, of: referenceImage, into: &referenceLuma)
        let resultSize = try Self.copyPlane(0, of: resultImage, into: &resultLuma)
        let referenceChromaSize = try Self.copyPlane(1, of: referenceImage, into: &referenceChroma)
        let resultChromaSize = try Self.copyPlane(1, of: resultImage, into: &resultChroma)
        guard referenceSize == resultSize, referenceChromaSize == resultChromaSize else {
            note("frame size differs")
            return
        }
        let ssim = SSIM.mean(reference: referenceLuma, distorted: resultLuma,
                             width: referenceSize.width, height: referenceSize.height)
        measurements.ssimSamples.append(ssim.isFinite ? ssim : 0)
        measurements.chromaSamples.append(ChromaDifference.mean(reference: referenceChroma,
                                                                distorted: resultChroma))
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

    /// Plane 0 is luma, one sample per pixel; plane 1 is Cb and Cr interleaved, two samples per
    /// pixel of that plane. The format keeps each 10-bit sample in the top bits of a
    /// little-endian 16-bit word, and a row can be longer than the plane is wide. Returns the
    /// plane's size in samples.
    private static func copyPlane(_ plane: Int, of image: CVPixelBuffer,
                                  into samples: inout [UInt16]) throws -> PlaneSize {
        let format = CVPixelBufferGetPixelFormatType(image)
        guard format == FramePairReader.pixelFormat, CVPixelBufferGetPlaneCount(image) == 2 else {
            throw VerifyError.unexpectedPixelFormat(format)
        }
        guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else {
            throw VerifyError.unexpectedPixelFormat(format)
        }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }

        let width = CVPixelBufferGetWidthOfPlane(image, plane) * (plane == 0 ? 1 : 2)
        let height = CVPixelBufferGetHeightOfPlane(image, plane)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
        guard width > 0, height > 0, bytesPerRow >= width * 2,
              let base = CVPixelBufferGetBaseAddressOfPlane(image, plane)
        else {
            throw VerifyError.unexpectedPixelFormat(format)
        }
        if samples.count != width * height {
            samples = [UInt16](repeating: 0, count: width * height)
        }
        samples.withUnsafeMutableBufferPointer { destination in
            guard let target = destination.baseAddress else { return }
            for row in 0..<height {
                let source = (base + row * bytesPerRow).assumingMemoryBound(to: UInt16.self)
                let line = target + row * width
                for column in 0..<width {
                    line[column] = UInt16(littleEndian: source[column]) >> 6
                }
            }
        }
        return PlaneSize(width: width, height: height)
    }
}

private struct PlaneSize: Equatable {
    var width: Int
    var height: Int
}
