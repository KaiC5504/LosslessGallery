import AVFoundation
import CoreMedia
import Foundation
import Photos
import GalleryCore

enum OriginalReadError: LocalizedError {
    case notOnDevice
    case noResource
    case unavailable

    var errorDescription: String? {
        switch self {
        case .notOnDevice: return "The original isn't on this iPhone"
        case .noResource: return "Photos has no original file for this video"
        case .unavailable: return "Photos did not hand over this video"
        }
    }
}

/// Every read is local only: an original that lives in iCloud is reported, never downloaded.
enum OriginalReader {
    static func resource(for asset: PHAsset, role: RenditionRole) -> PHAssetResource? {
        resource(in: PHAssetResource.assetResources(for: asset), role: role)
    }

    private static func resource(in resources: [PHAssetResource], role: RenditionRole) -> PHAssetResource? {
        let type: PHAssetResourceType = role == .original ? .video : .fullSizeVideo
        return resources.first { $0.type == type }
    }

    /// PhotoKit has no public size property. "fileSize" is the long-standing key-value name; the
    /// selector check keeps a future SDK without it from raising an Objective-C exception.
    static func fileSize(of resource: PHAssetResource) -> Int64? {
        guard resource.responds(to: NSSelectorFromString("fileSize")) else { return nil }
        return (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value
    }

    /// What the queue and the library's seal judge "already converted" by. The library asks this
    /// on the main actor, so the resources are listed once.
    static func photosVersion(of asset: PHAsset) -> PhotosVersion {
        let resources = PHAssetResource.assetResources(for: asset)
        let original = resource(in: resources, role: .original)
        let edited = resource(in: resources, role: .edited)
        var sizes: [RenditionRole: Int64] = [:]
        sizes[.original] = original.flatMap(fileSize(of:))
        sizes[.edited] = edited.flatMap(fileSize(of:))
        return PhotosVersion(hasEdit: edited != nil, sizes: sizes)
    }

    static func chunks(of r: PHAssetResource, chunkSize: Int = 4 << 20) -> AsyncThrowingStream<Data, Error> {
        precondition(chunkSize > 0)
        let consumer = PumpConsumer(ChunkPump(resource: r, chunkSize: chunkSize))
        return AsyncThrowingStream(unfolding: { try await consumer.pump.next() })
    }

    static func inventory(of asset: PHAsset) async throws -> (subtypes: Set<String>, tracks: TrackInventory) {
        let video = try await avAsset(for: asset, role: .original)
        let found = try await tracks(of: video)
        return (subtypes(of: asset), found)
    }

    static func subtypes(of asset: PHAsset) -> Set<String> {
        let subtypes = asset.mediaSubtypes
        var names: Set<String> = []
        if subtypes.contains(.videoHighFrameRate) { names.insert("highFrameRate") }
        if subtypes.contains(.videoCinematic) { names.insert("cinematic") }
        if subtypes.contains(.spatialMedia) { names.insert("spatial") }
        return names
    }

    static func tracks(of avAsset: AVAsset) async throws -> TrackInventory {
        var video: [String] = []
        for track in try await avAsset.loadTracks(withMediaType: .video) {
            video.append(try await code(of: track, spelledBy: TrackInventory.fourCharacterCode))
        }
        var audio: [String] = []
        for track in try await avAsset.loadTracks(withMediaType: .audio) {
            audio.append(try await code(of: track, spelledBy: TrackInventory.audioCode(formatID:)))
        }
        return TrackInventory(videoCodecs: video, audioCodecs: audio)
    }

    static func avAsset(for asset: PHAsset, role: RenditionRole) async throws -> AVAsset {
        let options = PHVideoRequestOptions()
        options.version = role == .original ? .original : .current
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = false
        return try await withCheckedThrowingContinuation { continuation in
            _ = PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, info in
                if let avAsset {
                    continuation.resume(returning: avAsset)
                } else if (info?[PHImageResultIsInCloudKey] as? Bool) == true {
                    continuation.resume(throwing: OriginalReadError.notOnDevice)
                } else if let error = info?[PHImageErrorKey] as? Error {
                    continuation.resume(throwing: OriginalReader.readable(error))
                } else {
                    continuation.resume(throwing: OriginalReadError.unavailable)
                }
            }
        }
    }

    static func readable(_ error: Error) -> Error {
        if needsNetwork(error as NSError) {
            return OriginalReadError.notOnDevice
        }
        return error
    }

    private static func needsNetwork(_ error: NSError) -> Bool {
        if error.domain == PHPhotosError.errorDomain,
           error.code == PHPhotosError.Code.networkAccessRequired.rawValue {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return needsNetwork(underlying)
        }
        return false
    }

    /// A track with several different formats is reported as all of them, which no rule accepts.
    private static func code(of track: AVAssetTrack, spelledBy spell: (UInt32) -> String) async throws -> String {
        let descriptions = try await track.load(.formatDescriptions)
        let codes = Set(descriptions.map { spell(CMFormatDescriptionGetMediaSubType($0)) }).sorted()
        return codes.isEmpty ? "none" : codes.joined(separator: "+")
    }
}

/// Turns PhotoKit's push delivery into a pull. The data handler blocks until the consumer has
/// taken each piece, so a slow consumer never makes the whole file pile up in memory.
private final class ChunkPump: @unchecked Sendable {
    private let resource: PHAssetResource
    private let chunkSize: Int

    private let lock = NSLock()
    private var started = false
    private var requestID: PHAssetResourceDataRequestID?
    private var pending: Data?
    private var waiter: CheckedContinuation<Data?, Error>?
    private var finished = false
    private var failure: Error?
    private var cancelled = false
    private let taken = DispatchSemaphore(value: 0)

    // The documentation only promises each handler a serial queue, not the same one, so this
    // keeps the completion from overtaking a data handler that is still blocked.
    private let producerLock = NSLock()
    private var buffer = Data()

    init(resource: PHAssetResource, chunkSize: Int) {
        self.resource = resource
        self.chunkSize = chunkSize
    }

    func next() async throws -> Data? {
        startIfNeeded()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.take(continuation)
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        lock.lock()
        guard !cancelled, !finished else {
            lock.unlock()
            return
        }
        cancelled = true
        pending = nil
        let waiting = waiter
        waiter = nil
        let id = requestID
        lock.unlock()

        taken.signal()
        waiting?.resume(throwing: CancellationError())
        if let id {
            PHAssetResourceManager.default().cancelDataRequest(id)
        }
    }

    private func startIfNeeded() {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        guard first else { return }
        // Off the consumer's thread, in case PhotoKit ever calls the blocking data handler
        // before requestData returns.
        DispatchQueue.global(qos: .userInitiated).async {
            self.start()
        }
    }

    private func start() {
        lock.lock()
        let alreadyCancelled = cancelled
        lock.unlock()
        guard !alreadyCancelled else { return }

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let id = PHAssetResourceManager.default().requestData(
            for: resource, options: options,
            dataReceivedHandler: { data in self.receive(data) },
            completionHandler: { error in self.complete(error) })

        lock.lock()
        requestID = id
        let cancelNow = cancelled
        lock.unlock()
        if cancelNow {
            PHAssetResourceManager.default().cancelDataRequest(id)
        }
    }

    private func take(_ continuation: CheckedContinuation<Data?, Error>) {
        lock.lock()
        if let piece = pending {
            pending = nil
            lock.unlock()
            taken.signal()
            continuation.resume(returning: piece)
        } else if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
        } else if finished {
            let failure = self.failure
            lock.unlock()
            if let failure {
                continuation.resume(throwing: failure)
            } else {
                continuation.resume(returning: nil)
            }
        } else {
            waiter = continuation
            lock.unlock()
        }
    }

    private func receive(_ data: Data) {
        producerLock.lock()
        defer { producerLock.unlock() }
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(offset + (chunkSize - buffer.count), data.endIndex)
            buffer.append(data[offset..<end])
            offset = end
            if buffer.count == chunkSize {
                let piece = buffer
                buffer = Data()
                guard hand(piece) else { return }
            }
        }
    }

    private func complete(_ error: Error?) {
        producerLock.lock()
        defer { producerLock.unlock() }
        if error == nil, !buffer.isEmpty {
            let rest = buffer
            buffer = Data()
            guard hand(rest) else { return }
        }

        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        finished = true
        failure = error.map(OriginalReader.readable)
        let waiting = waiter
        waiter = nil
        let outcome = failure
        lock.unlock()

        guard let waiting else { return }
        if let outcome {
            waiting.resume(throwing: outcome)
        } else {
            waiting.resume(returning: nil)
        }
    }

    /// Runs on PhotoKit's queue and blocks it until the consumer has the piece. False once the
    /// consumer has gone away.
    private func hand(_ piece: Data) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            return false
        }
        if let waiting = waiter {
            waiter = nil
            lock.unlock()
            waiting.resume(returning: piece)
            return true
        }
        pending = piece
        lock.unlock()

        taken.wait()
        lock.lock()
        defer { lock.unlock() }
        return !cancelled
    }
}

/// Held only by the stream, so when the consumer drops the stream (a write failed, the task
/// ended) the read is cancelled instead of leaving PhotoKit's queue blocked forever.
private final class PumpConsumer: @unchecked Sendable {
    let pump: ChunkPump

    init(_ pump: ChunkPump) {
        self.pump = pump
    }

    deinit {
        pump.cancel()
    }
}
