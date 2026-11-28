import AVFoundation
import CoreLocation
import CoreMedia
import Foundation
import Photos
import GalleryCore

/// What a sidecar records about the item itself, independent of any rendition.
struct AssetMetadata {
    var originalFilename: String
    var captureDate: Date?
    var latitude: Double?
    var longitude: Double?
    var cameraMake: String?
    var cameraModel: String?
    var isFavorite: Bool

    static func read(asset: PHAsset, resource: PHAssetResource, avAsset: AVAsset) async throws -> AssetMetadata {
        let items = try await avAsset.load(.metadata)
        let make = try await string(.quickTimeMetadataMake, in: items)
        let model = try await string(.quickTimeMetadataModel, in: items)
        let coordinate = asset.location?.coordinate
        return AssetMetadata(
            originalFilename: resource.originalFilename,
            captureDate: asset.creationDate,
            latitude: coordinate?.latitude,
            longitude: coordinate?.longitude,
            cameraMake: make,
            cameraModel: model,
            isFavorite: asset.isFavorite)
    }

    func sidecar(itemID: UUID, photosLocalIdentifier: String) -> Sidecar {
        Sidecar(
            itemID: itemID,
            photosLocalIdentifier: photosLocalIdentifier,
            originalFilename: originalFilename,
            captureDate: captureDate,
            latitude: latitude,
            longitude: longitude,
            cameraMake: cameraMake,
            cameraModel: cameraModel,
            isFavorite: isFavorite,
            mediaKind: .video,
            renditions: [])
    }

    private static func string(_ identifier: AVMetadataIdentifier, in items: [AVMetadataItem]) async throws -> String? {
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier).first else {
            return nil
        }
        return try await item.load(.stringValue)
    }
}

/// What a rendition records about its own master file.
struct MasterProperties {
    var pixelWidth: Int
    var pixelHeight: Int
    var durationSeconds: Double

    /// Dimensions as displayed, so a portrait video reads as taller than wide.
    static func read(from avAsset: AVAsset) async throws -> MasterProperties {
        let duration = try await avAsset.load(.duration)
        let track = try await videoTrack(of: avAsset)
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let shown = size.applying(transform)
        return MasterProperties(
            pixelWidth: Int(abs(shown.width).rounded()),
            pixelHeight: Int(abs(shown.height).rounded()),
            durationSeconds: duration.seconds)
    }

    /// Reads every compressed sample of the video track without decoding, so it costs one pass
    /// over the file.
    static func frameCount(of avAsset: AVAsset) async throws -> Int {
        let track = try await videoTrack(of: avAsset)
        let reader = try AVAssetReader(asset: avAsset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? OriginalReadError.unavailable
        }
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            count += CMSampleBufferGetNumSamples(sample)
        }
        guard reader.status == .completed else {
            throw reader.error ?? OriginalReadError.unavailable
        }
        return count
    }

    private static func videoTrack(of avAsset: AVAsset) async throws -> AVAssetTrack {
        guard let track = try await avAsset.loadTracks(withMediaType: .video).first else {
            throw OriginalReadError.unavailable
        }
        return track
    }
}
