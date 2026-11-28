import AVFoundation
import Combine
import Foundation
import Photos
import UIKit
import GalleryCore

/// Grid thumbnails. Photos ones come from one shared caching manager at cell size and never
/// from iCloud; vault ones are cached as JPEGs in Caches, which the system may empty.
final class ThumbnailProvider: ObservableObject, @unchecked Sendable {
    static let vaultShortSide: CGFloat = 360

    /// Bumped when the cache is cleared, so cells on screen ask again.
    @Published private(set) var generation = 0

    private let imageManager = PHCachingImageManager()
    private let folder: URL
    private let memory = NSCache<NSString, UIImage>()

    init(folder: URL) {
        self.folder = folder
        memory.countLimit = 500
    }

    /// A quick low-quality image first, then the real one.
    func photoThumbnails(for asset: PHAsset, pixelSize: CGSize) -> AsyncStream<UIImage> {
        let manager = imageManager
        return AsyncStream { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false
            let id = manager.requestImage(for: asset, targetSize: pixelSize, contentMode: .aspectFill,
                                          options: options) { image, info in
                if let image {
                    continuation.yield(image)
                }
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if !degraded {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in
                manager.cancelImageRequest(id)
            }
        }
    }

    /// The cached file if it is readable and newer than the master, otherwise a fresh frame.
    /// Nil only when the master itself cannot be read.
    func vaultThumbnail(itemID: UUID, master: URL, rendition: Rendition) async -> UIImage? {
        let key = NSString(string: "\(itemID.uuidString)/\(rendition.masterFilename)")
        if let cached = memory.object(forKey: key) {
            return cached
        }
        let folder = self.folder
        let file = folder.appendingPathComponent(itemID.uuidString).appendingPathExtension("jpg")
        let work = Task.detached(priority: .utility) { () async -> UIImage? in
            if let image = ThumbnailProvider.cachedImage(at: file, master: master) {
                return image
            }
            guard !Task.isCancelled else { return nil }
            return await ThumbnailProvider.generate(from: master, rendition: rendition, into: folder, file: file)
        }
        let image = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        if let image {
            memory.setObject(image, forKey: key)
        }
        return image
    }

    @MainActor
    func clearCache() throws {
        memory.removeAllObjects()
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        generation += 1
    }

    /// Deletes the cached frames of items that are no longer in the vault; purging an item does
    /// not touch the cache. Files not named after an item are left alone. Reads the disk, so not
    /// for the main actor.
    func removeCachedThumbnails(keeping itemIDs: Set<UUID>) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return
        }
        for file in files where file.pathExtension == "jpg" {
            guard let itemID = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  !itemIDs.contains(itemID) else { continue }
            // A frame that stays only costs disk space until the next launch.
            try? fileManager.removeItem(at: file)
        }
    }

    private static func cachedImage(at file: URL, master: URL) -> UIImage? {
        let fileManager = FileManager.default
        guard let cachedAt = (try? fileManager.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date else {
            return nil
        }
        // A replaced master keeps the item's ID, so the old frame would otherwise stay.
        if let masterAt = (try? fileManager.attributesOfItem(atPath: master.path))?[.modificationDate] as? Date,
           masterAt > cachedAt {
            return nil
        }
        guard let image = UIImage(contentsOfFile: file.path) else { return nil }
        return image.preparingForDisplay() ?? image
    }

    private static func generate(from master: URL, rendition: Rendition, into folder: URL,
                                 file: URL) async -> UIImage? {
        guard FileManager.default.fileExists(atPath: master.path) else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: master))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = boundingSquare(width: rendition.pixelWidth, height: rendition.pixelHeight)
        let seconds = max(0, min(1, rendition.durationSeconds / 2))
        guard let frame = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) else {
            return nil
        }
        let image = UIImage(cgImage: frame.image)
        if let data = image.jpegData(compressionQuality: 0.8) {
            // A failed write only costs a regeneration next time.
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        return image.preparingForDisplay() ?? image
    }

    /// A square whose side makes the short side 360 px whichever way the transform turns the
    /// frame. Zero means no limit, for videos that are already small.
    private static func boundingSquare(width: Int, height: Int) -> CGSize {
        let short = CGFloat(min(width, height))
        let long = CGFloat(max(width, height))
        guard short > 0 else { return CGSize(width: 640, height: 640) }
        guard short > vaultShortSide else { return .zero }
        let side = (vaultShortSide * long / short).rounded(.up)
        return CGSize(width: side, height: side)
    }
}
