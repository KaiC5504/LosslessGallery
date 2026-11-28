import AVFoundation
import Foundation
import Photos
import GalleryCore
import GalleryStore

enum VaultWriterError: LocalizedError {
    case special(String)
    case unknownSize
    case sizeMismatch(expected: Int64, read: Int64)
    case notEnoughSpace(needed: Int64, available: Int64)
    case masterChanged
    case missingFileExtension
    case outsideVault(String)
    case onlyCopy

    var errorDescription: String? {
        switch self {
        case .special(let reason):
            return "This video stays in Photos: \(reason)."
        case .unknownSize:
            return "Photos did not say how big this video is, so it was not imported."
        case .sizeMismatch(let expected, let read):
            return "Photos handed over \(Self.format(read)) of a \(Self.format(expected)) video, so it was not imported."
        case .notEnoughSpace(let needed, let available):
            return "Not enough free space: this video needs \(Self.format(needed)) plus "
                + "\(Self.format(VaultWriter.freeSpaceReserve)) to spare, and \(Self.format(available)) is free."
        case .masterChanged:
            return "The copy in the vault does not match what was read, so it was removed again."
        case .missingFileExtension:
            return "The converted file has no file extension."
        case .outsideVault(let path):
            return "\(path) is outside the vault."
        case .onlyCopy:
            return "This is the only copy of the video, so it was not removed."
        }
    }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Puts masters and sidecars into the vault. Either the whole item lands (master, sidecar and
/// index row) or nothing of it does. Calls for the same asset must not overlap.
final class VaultWriter: Sendable {
    /// The phone is kept from filling up completely.
    static let freeSpaceReserve: Int64 = 200 << 20

    private let layout: VaultLayout
    private let database: GalleryDatabase
    private let stagingRoot: URL
    private let importStaging: URL
    private let sidecarLock = NSLock()

    init(layout: VaultLayout, database: GalleryDatabase, stagingRoot: URL, importStaging: URL) {
        self.layout = layout
        self.database = database
        self.stagingRoot = stagingRoot
        self.importStaging = importStaging
    }

    /// Copies the original's exact bytes. An asset that is already in the vault is not copied
    /// again; its sidecar is returned.
    func importUntouched(asset: PHAsset) async throws -> Sidecar {
        if let existing = try database.item(photosLocalIdentifier: asset.localIdentifier) {
            return existing.sidecar
        }
        guard let resource = OriginalReader.resource(for: asset, role: .original) else {
            throw OriginalReadError.noResource
        }
        let avAsset = try await OriginalReader.avAsset(for: asset, role: .original)
        let tracks = try await OriginalReader.tracks(of: avAsset)
        let verdict = ConvertibilityRule.evaluate(subtypes: OriginalReader.subtypes(of: asset), tracks: tracks)
        if case .special(let reason) = verdict {
            throw VaultWriterError.special(reason)
        }
        guard let expectedSize = OriginalReader.fileSize(of: resource) else {
            throw VaultWriterError.unknownSize
        }
        try AppFolders.makeDirectoryExcludedFromBackup(layout.root)
        try checkFreeSpace(for: expectedSize)

        let metadata = try await AssetMetadata.read(asset: asset, resource: resource, avAsset: avAsset)
        let properties = try await MasterProperties.read(from: avAsset)
        let frameCount = try await MasterProperties.frameCount(of: avAsset)

        let staged = importStaging.appendingPathComponent(UUID().uuidString)
        let written = try await StagedWrite.write(chunks: OriginalReader.chunks(of: resource), to: staged)
        guard written.size == expectedSize else {
            try? FileManager.default.removeItem(at: staged)
            throw VaultWriterError.sizeMismatch(expected: expectedSize, read: written.size)
        }
        let rendition = Rendition(
            role: .original,
            masterFilename: "",
            level: .untouched,
            codec: TrackInventory.codecName(videoCode: tracks.videoCodecs[0]),
            originalSize: written.size,
            masterSize: written.size,
            originalSHA256: written.sha256,
            masterSHA256: written.sha256,
            pixelWidth: properties.pixelWidth,
            pixelHeight: properties.pixelHeight,
            durationSeconds: properties.durationSeconds,
            frameCount: frameCount)
        let fileExtension = URL(fileURLWithPath: metadata.originalFilename).pathExtension
        let sidecar = metadata.sidecar(itemID: UUID(), photosLocalIdentifier: asset.localIdentifier)
        do {
            return try install(staged: staged, sha256: written.sha256,
                               fileExtension: fileExtension.isEmpty ? "mov" : fileExtension,
                               rendition: rendition, into: sidecar, previous: nil)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
    }

    /// Adds the rendition for `role`, or replaces the one there. The master keeps `stagedFile`'s
    /// extension. The staged file is consumed: moved into the vault, or deleted if this fails.
    func commit(stagedFile: URL, asset: PHAsset, role: RenditionRole, level: CompressionLevel, codec: String,
                originalSHA256: String, originalSize: Int64, verification: VerificationRecord) async throws -> Sidecar {
        do {
            let fileExtension = stagedFile.pathExtension
            guard !fileExtension.isEmpty else { throw VaultWriterError.missingFileExtension }
            try AppFolders.makeDirectoryExcludedFromBackup(layout.root)

            let sha256 = try SHA256Stream.hashFile(at: stagedFile)
            let attributes = try FileManager.default.attributesOfItem(atPath: stagedFile.path)
            let masterSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let properties = try await MasterProperties.read(from: AVURLAsset(url: stagedFile))
            let rendition = Rendition(
                role: role,
                masterFilename: "",
                level: level,
                codec: codec,
                originalSize: originalSize,
                masterSize: masterSize,
                originalSHA256: originalSHA256,
                masterSHA256: sha256,
                pixelWidth: properties.pixelWidth,
                pixelHeight: properties.pixelHeight,
                durationSeconds: properties.durationSeconds,
                frameCount: verification.decodedFrameCount,
                verification: verification)

            // Reading the metadata awaits, so it happens before the lock; the item is looked up
            // again under the lock, where `markOriginalDeleted` cannot change it in between.
            var fresh: Sidecar?
            if try database.item(photosLocalIdentifier: asset.localIdentifier) == nil {
                guard let resource = OriginalReader.resource(for: asset, role: .original) else {
                    throw OriginalReadError.noResource
                }
                let original = try await OriginalReader.avAsset(for: asset, role: .original)
                fresh = try await AssetMetadata.read(asset: asset, resource: resource, avAsset: original)
                    .sidecar(itemID: UUID(), photosLocalIdentifier: asset.localIdentifier)
            }
            return try serialized {
                let previous = try database.item(photosLocalIdentifier: asset.localIdentifier)
                guard let sidecar = previous?.sidecar ?? fresh else {
                    throw CocoaError(.fileNoSuchFile, userInfo: [
                        NSLocalizedDescriptionKey: "This item left the vault while its converted file was being saved.",
                    ])
                }
                return try install(staged: stagedFile, sha256: sha256, fileExtension: fileExtension,
                                   rendition: rendition, into: sidecar, previous: previous)
            }
        } catch {
            try? FileManager.default.removeItem(at: stagedFile)
            throw error
        }
    }

    /// Deletes the item's masters, its sidecar and its index row, but only while its original is
    /// still in Photos: otherwise the vault holds the only copy. The original is not touched.
    func remove(itemID: UUID) throws {
        guard let record = try database.items().first(where: { $0.sidecar.itemID == itemID }) else { return }
        // The owner can delete the original in Photos at any time, so `originalDeletedAt` alone
        // is not enough; Photos is asked as well. Without full access it reports nothing, which
        // also refuses.
        guard let identifier = record.sidecar.photosLocalIdentifier,
              PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).count > 0,
              record.sidecar.renditions.allSatisfy({ $0.originalDeletedAt == nil })
        else {
            throw VaultWriterError.onlyCopy
        }
        let fileManager = FileManager.default
        let sidecarURL = layout.root.appendingPathComponent(record.sidecarRelativePath)
        for rendition in record.sidecar.renditions {
            guard let master = layout.masterURL(named: rendition.masterFilename,
                                                besideSidecarAt: record.sidecarRelativePath) else {
                throw VaultWriterError.outsideVault(rendition.masterFilename)
            }
            if fileManager.fileExists(atPath: master.path) {
                try fileManager.removeItem(at: master)
            }
        }
        if fileManager.fileExists(atPath: sidecarURL.path) {
            try fileManager.removeItem(at: sidecarURL)
        }
        try database.delete(itemID: itemID)
    }

    /// Records that the item's Photos original was deleted, on every rendition that does not
    /// say so yet. The sidecar is written before the index, so if the index write fails the
    /// record of truth already has it and a rebuild brings the index level. Masters are never
    /// touched.
    func markOriginalDeleted(itemID: UUID, at date: Date) throws {
        try serialized {
            guard let record = try database.items().first(where: { $0.sidecar.itemID == itemID }) else {
                throw CocoaError(.fileNoSuchFile,
                                 userInfo: [NSLocalizedDescriptionKey: "This item is no longer in the vault index."])
            }
            var sidecar = record.sidecar
            for index in sidecar.renditions.indices where sidecar.renditions[index].originalDeletedAt == nil {
                sidecar.renditions[index].originalDeletedAt = date
            }
            let sidecarURL = layout.root.appendingPathComponent(record.sidecarRelativePath)
            try SidecarCodec.encode(sidecar).write(to: sidecarURL, options: .atomic)
            try database.upsert(sidecar, sidecarRelativePath: record.sidecarRelativePath)
        }
    }

    /// Both `commit` and `markOriginalDeleted` read a sidecar, change it and write it back; run
    /// unguarded, one would overwrite the other. Synchronous, so the lock is never held across
    /// a suspension.
    private func serialized<T>(_ body: () throws -> T) rethrows -> T {
        sidecarLock.lock()
        defer { sidecarLock.unlock() }
        return try body()
    }

    private func install(staged: URL, sha256: String, fileExtension: String, rendition: Rendition,
                         into base: Sidecar, previous: ItemRecord?) throws -> Sidecar {
        let fileManager = FileManager.default
        var sidecar = base
        var rendition = rendition
        let masterURL = layout.masterURL(for: sidecar, role: rendition.role, fileExtension: fileExtension)
        rendition.masterFilename = masterURL.lastPathComponent

        let replacedIndex = sidecar.renditions.firstIndex { $0.role == rendition.role }
        let replacedName = replacedIndex.map { sidecar.renditions[$0].masterFilename }
        if let replacedIndex {
            sidecar.renditions[replacedIndex] = rendition
        } else {
            sidecar.renditions.append(rendition)
        }

        let sidecarURL = layout.sidecarURL(for: sidecar)
        let relativePath = try self.relativePath(of: sidecarURL)
        try fileManager.createDirectory(at: sidecarURL.deletingLastPathComponent(),
                                        withIntermediateDirectories: true)

        // The master being replaced may have the same name; it waits in staging until the new
        // item is fully in place.
        var setAside: URL?
        if replacedName == rendition.masterFilename, fileManager.fileExists(atPath: masterURL.path) {
            let aside = stagingRoot.appendingPathComponent(UUID().uuidString)
            try fileManager.moveItem(at: masterURL, to: aside)
            setAside = aside
        }

        var moved = false
        var wroteSidecar = false
        do {
            try fileManager.moveItem(at: staged, to: masterURL)
            moved = true
            guard try SHA256Stream.hashFile(at: masterURL) == sha256 else {
                throw VaultWriterError.masterChanged
            }
            try SidecarCodec.encode(sidecar).write(to: sidecarURL, options: .atomic)
            wroteSidecar = true
            try database.upsert(sidecar, sidecarRelativePath: relativePath)
        } catch {
            if moved {
                try? fileManager.removeItem(at: masterURL)
            }
            if let setAside {
                try? fileManager.moveItem(at: setAside, to: masterURL)
            }
            if wroteSidecar {
                if let previous, let data = try? SidecarCodec.encode(previous.sidecar) {
                    try? data.write(to: sidecarURL, options: .atomic)
                } else if previous == nil {
                    try? fileManager.removeItem(at: sidecarURL)
                }
            }
            throw error
        }

        if let setAside {
            try? fileManager.removeItem(at: setAside)
        }
        if let replacedName, replacedName != rendition.masterFilename {
            try? fileManager.removeItem(at: sidecarURL.deletingLastPathComponent().appendingPathComponent(replacedName))
        }
        return sidecar
    }

    private func checkFreeSpace(for size: Int64) throws {
        let values = try layout.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values.volumeAvailableCapacityForImportantUsage else { return }
        if available < size + Self.freeSpaceReserve {
            throw VaultWriterError.notEnoughSpace(needed: size, available: available)
        }
    }

    /// The path the index and the scanner use: relative to the vault root, "/"-separated.
    private func relativePath(of url: URL) throws -> String {
        let root = layout.root.pathComponents
        let parts = url.pathComponents
        guard parts.count > root.count, Array(parts.prefix(root.count)) == root else {
            throw VaultWriterError.outsideVault(url.path)
        }
        return parts.dropFirst(root.count).joined(separator: "/")
    }
}
