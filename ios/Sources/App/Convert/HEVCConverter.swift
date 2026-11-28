import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import GalleryCore

enum HEVCConverterError: LocalizedError {
    case noVideoTrack
    case unsupported(String)
    case readFailed
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "This video has no picture to convert"
        case .unsupported(let reason): return "This iPhone can't convert this video: \(reason)"
        case .readFailed: return "The original could not be read to the end"
        case .writeFailed: return "The converted file could not be written"
        }
    }
}

/// Re-encodes the video track with the hardware HEVC encoder and copies every audio track sample
/// for sample. One instance per conversion.
final class HEVCConverter: @unchecked Sendable {
    static let encoderName = "videotoolbox hevc x0.5"

    private let queue = DispatchQueue(label: "HEVCConverter", qos: .utility)
    private let lock = NSLock()
    private var cancelRequested = false

    // Only touched on `queue`. Samples are appended only there and only while `continuation` is
    // set, so once `end` has run nothing appends and the writer can be cancelled from elsewhere.
    private var continuation: CheckedContinuation<Int, Error>?
    private var open: [Channel] = []
    private var frames = 0
    private var reportedProgress = 0.0
    private var watchdog: DispatchSourceTimer?

    init() {}

    /// Writes a QuickTime movie to `url`, replacing any file there. Every timestamp, the stored
    /// pixel size, rotation, colour tags and HDR are kept; timed metadata, subtitle and other track
    /// kinds are not copied. On failure or cancellation nothing is left at `url`.
    func convert(asset: AVAsset, to url: URL, bitrateFraction: Double = 0.5,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> (encoder: String, frames: Int) {
        try await withTaskCancellationHandler {
            do {
                let frames = try await self.run(asset: asset, url: url, fraction: bitrateFraction,
                                                progress: progress)
                return (encoder: "videotoolbox hevc x\(bitrateFraction)", frames: frames)
            } catch {
                if self.isCancelRequested { throw CancellationError() }
                throw error
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelRequested = true
        lock.unlock()
        queue.async { self.end(.failure(CancellationError())) }
    }

    /// Dolby Vision rides in the sample entry as a dvcC, dvvC or dvwC box (the camera's profile 8.4
    /// is hvc1 plus dvvC), or as its own codec type for profile 5.
    static func carriesDolbyVision(_ asset: AVAsset) async -> Bool {
        guard let tracks = try? await asset.loadTracks(withMediaType: .video) else { return false }
        for track in tracks {
            guard let formats = try? await track.load(.formatDescriptions) else { continue }
            if formats.contains(where: isDolbyVision) { return true }
        }
        return false
    }

    private static func isDolbyVision(_ format: CMFormatDescription) -> Bool {
        let codec = TrackInventory.fourCharacterCode(CMFormatDescriptionGetMediaSubType(format))
        if ["dvh1", "dvhe", "dva1", "dvav"].contains(codec) { return true }
        return format.descriptionAtoms.keys.contains { ["dvcC", "dvvC", "dvwC"].contains($0) }
    }

    private var isCancelRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelRequested
    }

    private func throwIfCancelled() throws {
        if isCancelRequested { throw CancellationError() }
    }

    private func run(asset: AVAsset, url: URL, fraction: Double,
                     progress: @escaping @Sendable (Double) -> Void) async throws -> Int {
        try? FileManager.default.removeItem(at: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else { throw HEVCConverterError.noVideoTrack }
        guard videoTracks.count == 1 else { throw HEVCConverterError.unsupported("more than one video track") }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let (duration, metadata, trackGroups) = try await asset.load(.duration, .metadata, .trackGroups)
        try throwIfCancelled()

        let reader = try AVAssetReader(asset: asset)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        do {
            writer.metadata = metadata
            let video = try await addVideo(videoTrack, fraction: fraction, reader: reader, writer: writer)
            var channels = [video]
            var audioInputs: [CMPersistentTrackID: AVAssetWriterInput] = [:]
            for track in audioTracks {
                let audio = try await addAudio(track, reader: reader, writer: writer)
                let trackID = track.trackID
                channels.append(audio)
                audioInputs[trackID] = audio.input
            }
            addGroups(trackGroups, inputs: audioInputs, writer: writer)
            try throwIfCancelled()

            guard reader.startReading() else { throw reader.error ?? HEVCConverterError.readFailed }
            guard writer.startWriting() else { throw writer.error ?? HEVCConverterError.writeFailed }
            // Source time zero is movie time zero, so every sample keeps its presentation time, a
            // first frame that starts late included.
            writer.startSession(atSourceTime: .zero)
            progress(0)
            let frames = try await copySamples(channels, reader: reader, writer: writer,
                                               duration: duration.seconds, progress: progress)
            await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
                writer.finishWriting { finished.resume() }
            }
            guard writer.status == .completed else { throw writer.error ?? HEVCConverterError.writeFailed }
            try throwIfCancelled()
            progress(1)
            return frames
        } catch {
            finishOpenInputs()
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func addVideo(_ track: AVAssetTrack, fraction: Double, reader: AVAssetReader,
                          writer: AVAssetWriter) async throws -> Channel {
        let (formats, transform, timeScale) = try await track.load(.formatDescriptions, .preferredTransform,
                                                                   .naturalTimeScale)
        let (dataRate, metadata) = try await track.load(.estimatedDataRate, .metadata)
        guard let format = formats.first else { throw HEVCConverterError.noVideoTrack }
        let source = VideoSource(format)
        let bitrate = HEVCPlan.targetBitrate(sourceBitsPerSecond: Double(dataRate), fraction: fraction)
        let settings = source.writerSettings(bitrate: bitrate)
        // An input built from settings the writer cannot take raises an Objective-C exception.
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw HEVCConverterError.unsupported("the encoder refused \(source.summary)")
        }

        // Without wide colour allowed the reader may match BT.2020 frames to BT.709, and the
        // result would then carry converted pixels under the source's tags.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: source.pixelFormat,
            AVVideoAllowWideColorKey: true,
        ])
        output.alwaysCopiesSampleData = false
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.transform = transform
        // The source's own time scale holds its timestamps exactly; the default 600 would round
        // them, and the edit list's times with them.
        if timeScale > 0 {
            input.mediaTimeScale = timeScale
            writer.movieTimeScale = timeScale
        }
        input.metadata = metadata
        let channel = Channel(output: output, input: input, isVideo: true)
        try attach(channel, reader: reader, writer: writer, what: "the video track")
        return channel
    }

    private func addAudio(_ track: AVAssetTrack, reader: AVAssetReader,
                          writer: AVAssetWriter) async throws -> Channel {
        let (formats, isEnabled, metadata) = try await track.load(.formatDescriptions, .isEnabled, .metadata)
        let (language, extendedLanguage) = try await track.load(.languageCode, .extendedLanguageTag)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: formats.first)
        input.expectsMediaDataInRealTime = false
        input.marksOutputTrackAsEnabled = isEnabled
        input.languageCode = language
        input.extendedLanguageTag = extendedLanguage
        input.metadata = metadata
        let channel = Channel(output: output, input: input, isVideo: false)
        try attach(channel, reader: reader, writer: writer, what: "an audio track")
        return channel
    }

    private func attach(_ channel: Channel, reader: AVAssetReader, writer: AVAssetWriter, what: String) throws {
        guard reader.canAdd(channel.output) else { throw HEVCConverterError.unsupported("\(what) can't be read") }
        guard writer.canAdd(channel.input) else { throw HEVCConverterError.unsupported("\(what) can't be written") }
        reader.add(channel.output)
        writer.add(channel.input)
    }

    /// An alternate group (a spatial and a stereo version of the same sound) tells a player to
    /// pick one of its tracks rather than play them all.
    private func addGroups(_ groups: [AVAssetTrackGroup], inputs: [CMPersistentTrackID: AVAssetWriterInput],
                           writer: AVAssetWriter) {
        for group in groups {
            let members = group.trackIDs.compactMap { inputs[$0.int32Value] }
            guard members.count > 1, members.count == group.trackIDs.count else { continue }
            let inputGroup = AVAssetWriterInputGroup(
                inputs: members, defaultInput: members.first(where: \.marksOutputTrackAsEnabled))
            if writer.canAdd(inputGroup) { writer.add(inputGroup) }
        }
    }

    private func copySamples(_ channels: [Channel], reader: AVAssetReader, writer: AVAssetWriter,
                             duration: Double, progress: @escaping @Sendable (Double) -> Void) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            // Queued ahead of every pump callback, so the pumps always find the continuation set.
            queue.async {
                self.continuation = continuation
                self.open = channels
                self.watch(writer)
                if self.isCancelRequested { self.end(.failure(CancellationError())) }
            }
            for channel in channels {
                self.pump(channel, reader: reader, writer: writer, duration: duration, progress: progress)
            }
        }
    }

    private func pump(_ channel: Channel, reader: AVAssetReader, writer: AVAssetWriter,
                      duration: Double, progress: @escaping @Sendable (Double) -> Void) {
        channel.input.requestMediaDataWhenReady(on: queue) { [self] in
            while continuation != nil, channel.input.isReadyForMoreMediaData {
                if isCancelRequested {
                    end(.failure(CancellationError()))
                    return
                }
                guard let sample = channel.output.copyNextSampleBuffer() else {
                    outputEnded(channel, reader: reader)
                    return
                }
                // Skipping a picture-less buffer would surface later as an unexplained frame-count
                // mismatch, and the encoder would refuse it anyway.
                if channel.isVideo, CMSampleBufferGetImageBuffer(sample) == nil {
                    end(.failure(HEVCConverterError.readFailed))
                    return
                }
                guard channel.input.append(sample) else {
                    end(.failure(writer.error ?? HEVCConverterError.writeFailed))
                    return
                }
                if channel.isVideo { frameWritten(sample, duration: duration, progress: progress) }
            }
        }
    }

    private func outputEnded(_ channel: Channel, reader: AVAssetReader) {
        switch reader.status {
        case .failed:
            end(.failure(reader.error ?? HEVCConverterError.readFailed))
        case .cancelled:
            end(.failure(CancellationError()))
        default:
            channel.input.markAsFinished()
            open.removeAll { $0.input === channel.input }
            if open.isEmpty { end(.success(frames)) }
        }
    }

    private func frameWritten(_ sample: CMSampleBuffer, duration: Double, progress: @Sendable (Double) -> Void) {
        frames += 1
        guard duration.isFinite, duration > 0 else { return }
        let done = min(max(CMSampleBufferGetPresentationTimeStamp(sample).seconds / duration, 0), 1)
        if done >= reportedProgress + 0.01 {
            reportedProgress = done
            progress(done)
        }
    }

    /// A writer that fails (a full disk, say) may never ask for more data again, which would leave
    /// the pumps waiting for ever.
    private func watch(_ writer: AVAssetWriter) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(1), leeway: .milliseconds(200))
        timer.setEventHandler {
            if writer.status == .failed {
                self.end(.failure(writer.error ?? HEVCConverterError.writeFailed))
            }
        }
        timer.resume()
        watchdog = timer
    }

    private func end(_ result: Result<Int, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        watchdog?.cancel()
        watchdog = nil
        continuation.resume(with: result)
    }

    /// Until an input is marked finished AVFoundation keeps calling its block, which also keeps the
    /// writer alive.
    private func finishOpenInputs() {
        queue.sync {
            for channel in open { channel.input.markAsFinished() }
            open = []
        }
    }
}

private struct Channel {
    let output: AVAssetReaderTrackOutput
    let input: AVAssetWriterInput
    let isVideo: Bool
}

private struct VideoSource {
    let width: Int
    let height: Int
    let primaries: String?
    let transfer: String?
    let matrix: String?
    let isTenBit: Bool
    let isFullRange: Bool
    let pixelAspectRatio: (horizontal: Int, vertical: Int)?

    init(_ format: CMFormatDescription) {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        width = Int(dimensions.width)
        height = Int(dimensions.height)
        let transfer = format.stringExtension(kCMFormatDescriptionExtension_TransferFunction)
        self.transfer = transfer
        primaries = format.stringExtension(kCMFormatDescriptionExtension_ColorPrimaries)
        matrix = format.stringExtension(kCMFormatDescriptionExtension_YCbCrMatrix)

        // BT.2100 allows HLG and PQ only at 10 bits or more.
        let hdrTransfers = [kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG,
                            kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ].map { $0 as String }
        let isHDR = transfer.map { hdrTransfers.contains($0) } ?? false
        isTenBit = isHDR || (format.lumaBitDepth ?? 8) > 8
        isFullRange = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool ?? false

        if let ratio = CMFormatDescriptionGetExtension(
               format, extensionKey: kCMFormatDescriptionExtension_PixelAspectRatio) as? [String: Any],
           let horizontal = ratio[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String] as? Int,
           let vertical = ratio[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String] as? Int,
           horizontal > 0, vertical > 0, horizontal != vertical {
            pixelAspectRatio = (horizontal, vertical)
        } else {
            pixelAspectRatio = nil
        }
    }

    var pixelFormat: OSType {
        switch (isTenBit, isFullRange) {
        case (true, false): return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case (true, true): return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        case (false, false): return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case (false, true): return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }
    }

    var summary: String {
        let colour = [primaries, transfer, matrix].map { $0 ?? "untagged" }.joined(separator: "/")
        return "\(width)×\(height), \(isTenBit ? 10 : 8)-bit, colour \(colour)"
    }

    func writerSettings(bitrate: Int) -> [String: Any] {
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoProfileLevelKey: isTenBit
                ? (kVTProfileLevel_HEVC_Main10_AutoLevel as String)
                : (kVTProfileLevel_HEVC_Main_AutoLevel as String),
            // Bounds how far the player decodes to land on a scrubbed frame.
            AVVideoMaxKeyFrameIntervalDurationKey: 2,
        ]
        if isTenBit {
            // With HLG input this has the encoder generate Dolby Vision metadata, as the camera does.
            compression[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] =
                kVTHDRMetadataInsertionMode_Auto as String
        }
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        // The writer wants all three or none; a source missing one keeps the tags its decoded
        // frames carry.
        if let primaries, let transfer, let matrix {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: primaries,
                AVVideoTransferFunctionKey: transfer,
                AVVideoYCbCrMatrixKey: matrix,
            ]
        }
        if let pixelAspectRatio {
            settings[AVVideoPixelAspectRatioKey] = [
                AVVideoPixelAspectRatioHorizontalSpacingKey: pixelAspectRatio.horizontal,
                AVVideoPixelAspectRatioVerticalSpacingKey: pixelAspectRatio.vertical,
            ]
        }
        return settings
    }
}

private extension CMFormatDescription {
    func stringExtension(_ key: CFString) -> String? {
        CMFormatDescriptionGetExtension(self, extensionKey: key) as? String
    }

    /// The boxes inside the sample entry, keyed by type: hvcC, dvvC and so on.
    var descriptionAtoms: [String: Any] {
        CMFormatDescriptionGetExtension(
            self, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] ?? [:]
    }

    /// Byte 17 of the HEVC decoder configuration record (ISO/IEC 14496-15) ends in bitDepthLumaMinus8.
    var lumaBitDepth: Int? {
        guard let record = descriptionAtoms["hvcC"] as? Data, record.count > 17 else { return nil }
        return 8 + Int(record[record.startIndex + 17] & 0x07)
    }
}
