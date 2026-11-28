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
    case notTrashed
    case noRendition(RenditionRole)
    case backupMismatch
    case unexpectedSidecar(String)
    case purgeIncomplete(removed: Int, failures: [String])
    case notOwnFile(String)
    case filesMissing
    case notUntouched
    case sidecarAheadOfIndex(String)
    case masterPathTaken(String)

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
        case .notTrashed:
            return "This video is not in Recently Deleted, so it was not deleted."
        case .noRendition(let role):
            return "This item has no \(role == .edited ? "edited" : "original") version in the vault."
        case .backupMismatch:
            return "The PC's copy does not match the original's checksum, so it was not recorded as a backup."
        case .unexpectedSidecar(let path):
            return "The sidecar at \(path) belongs to a different item, so it was left alone."
        case .purgeIncomplete(let removed, let failures):
            return "Removed \(removed) expired video\(removed == 1 ? "" : "s"); "
                + "\(failures.count) could not be removed: \(failures.joined(separator: "; "))"
        case .notOwnFile(let name):
            return "The sidecar names \(name), which does not look like this video's own file, so nothing "
                + "was deleted. Check the sidecar in Files."
        case .filesMissing:
            return "None of this video's files are left in the vault, so it cannot be restored. "
                + "Delete it now to finish removing it."
        case .notUntouched:
            return "This video has a converted version in the vault, so it was not removed."
        case .sidecarAheadOfIndex(let detail):
            return "The change was saved in the video's sidecar file, but the library index could not be "
                + "updated and the file could not be put back, so the two disagree (\(detail)). "
                + "Storage → Rebuild index brings the index level with the file."
        case .masterPathTaken(let name):
            return "Something in the vault already has the name \(name) and belongs elsewhere, so the converted "
                + "file was not saved. Nothing was deleted."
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
    /// again; its sidecar is returned, out of Recently Deleted if it was there.
    func importUntouched(asset: PHAsset) async throws -> Sidecar {
        if try database.item(photosLocalIdentifier: asset.localIdentifier) != nil,
           let existing = try serialized({ try keepExisting(photosLocalIdentifier: asset.localIdentifier) }) {
            return existing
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
            // Asked again under the lock: a commit for the same asset may have landed meanwhile.
            return try serialized {
                if let existing = try keepExisting(photosLocalIdentifier: asset.localIdentifier) {
                    try? FileManager.default.removeItem(at: staged)
                    return existing
                }
                return try install(staged: staged, sha256: written.sha256,
                                   fileExtension: fileExtension.isEmpty ? "mov" : fileExtension,
                                   rendition: rendition, into: sidecar, previous: nil)
            }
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
                var previous = try database.item(photosLocalIdentifier: asset.localIdentifier)
                if let indexed = previous, let onDisk = try sidecarOnDisk(of: indexed) {
                    previous = ItemRecord(sidecar: onDisk, sidecarRelativePath: indexed.sidecarRelativePath)
                }
                guard var sidecar = previous?.sidecar ?? fresh else {
                    throw CocoaError(.fileNoSuchFile, userInfo: [
                        NSLocalizedDescriptionKey: "This item left the vault while its converted file was being saved.",
                    ])
                }
                // A trashed item's original shows in the grid as unconverted; converting it again
                // means keeping it, not a new master quietly waiting to be purged.
                sidecar.trashedAt = nil
                return try install(staged: stagedFile, sha256: sha256, fileExtension: fileExtension,
                                   rendition: rendition, into: sidecar, previous: previous)
            }
        } catch {
            try? FileManager.default.removeItem(at: stagedFile)
            throw error
        }
    }

    /// Deletes an untouched import's masters, its sidecar and its index row, but only while its
    /// original is still in Photos: otherwise the vault holds the only copy. The original is not
    /// touched. An item with any converted rendition is refused.
    func remove(itemID: UUID) throws {
        try serialized {
            let records = try database.items()
            guard let record = records.first(where: { $0.sidecar.itemID == itemID }) else { return }
            // The caller chose the item from an earlier read; a commit since then may have added a
            // converted master, and the file may be ahead of the row.
            let onDisk = try sidecarOnDisk(of: record)
            let current = onDisk ?? record.sidecar
            let renditions = current.renditions + record.sidecar.renditions
            guard !renditions.isEmpty, renditions.allSatisfy({
                $0.level == .untouched && $0.masterSHA256.lowercased() == $0.originalSHA256.lowercased()
            }) else {
                throw VaultWriterError.notUntouched
            }
            // The owner can delete the original in Photos at any time, so `originalDeletedAt` alone
            // is not enough; Photos is asked as well. Without full access it reports nothing, which
            // also refuses.
            guard let identifier = current.photosLocalIdentifier,
                  identifier == record.sidecar.photosLocalIdentifier,
                  PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).count > 0,
                  renditions.allSatisfy({ $0.originalDeletedAt == nil })
            else {
                throw VaultWriterError.onlyCopy
            }
            let masters = try ownMasters(of: renditions, record: record, onDisk: onDisk, others: records)
            let sidecarURL = try ownSidecar(of: record)
            let fileManager = FileManager.default
            for master in masters {
                try fileManager.removeItem(at: master)
            }
            if let sidecarURL {
                try fileManager.removeItem(at: sidecarURL)
            }
            try database.delete(itemID: itemID)
        }
    }

    /// Records that the item's Photos original was deleted, on every rendition that does not
    /// say so yet. The sidecar is written before the index, so if the index write fails the
    /// record of truth already has it and a rebuild brings the index level. Masters are never
    /// touched.
    ///
    /// This and the setters below wait for the writer's lock, which a commit holds while it
    /// hashes a master that can be gigabytes long: do not call them on the main actor.
    func markOriginalDeleted(itemID: UUID, at date: Date) throws {
        let mark: (inout Sidecar) -> Void = { sidecar in
            for index in sidecar.renditions.indices where sidecar.renditions[index].originalDeletedAt == nil {
                sidecar.renditions[index].originalDeletedAt = date
            }
        }
        try serialized {
            let record = try requireIndexRecord(itemID: itemID)
            let onDisk: Sidecar?
            do {
                onDisk = try sidecarOnDisk(of: record)
            } catch {
                // Photos has already deleted the original, so the fact is kept somewhere even when
                // the file cannot be read; the file itself is left for the owner to look at, and a
                // rebuild keeps rows whose sidecar is unreadable.
                var indexed = record.sidecar
                mark(&indexed)
                if indexed != record.sidecar {
                    try database.upsert(indexed, sidecarRelativePath: record.sidecarRelativePath)
                }
                return
            }
            _ = try apply(mark, to: record, onDisk: onDisk, undoingOnIndexFailure: false)
        }
    }

    /// Photos drops a video from its albums once the original is deleted, so the titles are
    /// kept here. Waits behind a commit's hashing: not for the main actor.
    func setAlbums(itemID: UUID, _ albums: [String]) throws {
        try update(itemID: itemID) { sidecar in
            sidecar.albums = albums
        }
    }

    /// Only a backup of this rendition's own original is recorded: anything else would let the
    /// Delete screen call an original backed up when it is not. Waits behind a commit's hashing:
    /// not for the main actor.
    func recordBackup(itemID: UUID, role: RenditionRole, _ backup: OriginalBackup) throws {
        try update(itemID: itemID) { sidecar in
            guard let index = sidecar.renditions.firstIndex(where: { $0.role == role }) else {
                throw VaultWriterError.noRendition(role)
            }
            guard sidecar.renditions[index].originalSHA256.lowercased() == backup.sha256.lowercased() else {
                throw VaultWriterError.backupMismatch
            }
            sidecar.renditions[index].originalBackup = backup
        }
    }

    /// Waits behind a commit's hashing: not for the main actor.
    func setFavorite(itemID: UUID, _ isFavorite: Bool) throws {
        try update(itemID: itemID) { sidecar in
            sidecar.isFavorite = isFavorite
        }
    }

    /// Only marks the item; every file stays where it is. Trashing it again keeps the first
    /// date, so the 30 days are not extended. Waits behind a commit's hashing: not for the main
    /// actor.
    func trash(itemID: UUID, at date: Date) throws {
        try update(itemID: itemID) { sidecar in
            if sidecar.trashedAt == nil {
                sidecar.trashedAt = date
            }
        }
    }

    /// Refuses only an item none of whose masters is left: back in the grid it would have nothing
    /// to play. With some left it is restored, so that `purgeExpired` cannot later remove a
    /// surviving master that may be the only copy; the vault scan reports the missing file.
    /// Waits behind a commit's hashing: not for the main actor.
    func restore(itemID: UUID) throws {
        try serialized {
            let record = try requireIndexRecord(itemID: itemID)
            let onDisk = try sidecarOnDisk(of: record)
            let current = onDisk ?? record.sidecar
            guard current.trashedAt != nil || record.sidecar.trashedAt != nil else { return }
            let fileManager = FileManager.default
            let anyLeft = current.renditions.contains { rendition in
                guard let master = layout.masterURL(named: rendition.masterFilename,
                                                    besideSidecarAt: record.sidecarRelativePath) else { return false }
                return fileManager.fileExists(atPath: master.path)
            }
            guard anyLeft else { throw VaultWriterError.filesMissing }
            _ = try apply({ $0.trashedAt = nil }, to: record, onDisk: onDisk)
        }
    }

    /// Deletes a trashed item for good, whether or not its original is still in Photos. Besides
    /// `purgeExpired`, only the Recently Deleted screen may call this.
    ///
    /// Masters go first, then the sidecar, then the index row. A crash part-way leaves a sidecar
    /// or an index row whose master is missing, which the vault scan reports and which still shows
    /// in Recently Deleted, where purging again finishes the job. No order that removes a record
    /// first could promise that: it would leave a master nothing points at.
    func purge(itemID: UUID) throws {
        try serialized {
            let records = try database.items()
            guard let record = records.first(where: { $0.sidecar.itemID == itemID }) else { return }
            _ = try purgeLocked(record, others: records, expiredAt: nil)
        }
    }

    /// Purges every trashed item whose 30 days are up. One that fails does not stop the rest; the
    /// failures are thrown together at the end.
    func purgeExpired(now: Date) throws -> Int {
        // Read once: decoding the whole index per item would make this quadratic. Each item is
        // still checked against its own sidecar file under the lock, and a master another item
        // added since cannot carry this item's name.
        let records = try database.items()
        let candidates = records.filter { record in
            record.sidecar.trashedAt.map { TrashPolicy.isExpired(trashedAt: $0, now: now) } ?? false
        }
        var removed = 0
        var failures: [String] = []
        for candidate in candidates {
            do {
                if try serialized({ try purgeLocked(candidate, others: records, expiredAt: now) }) {
                    removed += 1
                }
            } catch {
                failures.append("\(candidate.sidecar.originalFilename): \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            throw VaultWriterError.purgeIncomplete(removed: removed, failures: failures)
        }
        return removed
    }

    /// Reads the index and the vault's files with the lock held, so the scan never catches a write
    /// half done, such as a purge that has removed a master but not yet its sidecar. Waits behind
    /// a commit's hashing: not for the main actor.
    func scanVault() throws -> VaultSnapshot {
        try serialized {
            try VaultSnapshot.take(layout: layout, database: database)
        }
    }

    /// Adds or refreshes the index row of every readable sidecar and removes nothing. The scan and
    /// the merge share one hold of the lock: run apart, a trash between them would be undone in
    /// the row but not the file, and a removed item would get its row back. Waits behind a
    /// commit's hashing: not for the main actor.
    func rebuildIndex() throws -> VaultSnapshot {
        try serialized {
            var snapshot = try VaultSnapshot.take(layout: layout, database: database)
            try database.mergeIndex(from: snapshot.report.sidecars)
            snapshot.indexedItemIDs?.formUnion(snapshot.report.sidecars.map(\.sidecar.itemID))
            return snapshot
        }
    }

    /// Developer only: empties the index and returns how many rows it had. No vault file is
    /// touched. Waits behind a commit's hashing: not for the main actor.
    func emptyIndex() throws -> Int {
        try serialized {
            let count = try database.items().count
            try database.rebuildIndex(from: [])
            return count
        }
    }

    /// Every method that reads an item's record and writes it back takes this lock; run
    /// unguarded, one would overwrite the other. Synchronous, so the lock is never held across
    /// a suspension. NSLock is not reentrant: nothing called inside may take it again.
    private func serialized<T>(_ body: () throws -> T) rethrows -> T {
        sidecarLock.lock()
        defer { sidecarLock.unlock() }
        return try body()
    }

    private func indexRecord(itemID: UUID) throws -> ItemRecord? {
        try database.items().first { $0.sidecar.itemID == itemID }
    }

    /// The sidecar file is the record of truth. If an earlier index write failed, the index row
    /// is behind it, and changing the row's copy would write the older state back over the file.
    /// Nil when the file is missing.
    private func sidecarOnDisk(of record: ItemRecord) throws -> Sidecar? {
        let url = layout.root.appendingPathComponent(record.sidecarRelativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let sidecar = try SidecarCodec.decode(Data(contentsOf: url))
        guard sidecar.itemID == record.sidecar.itemID else {
            throw VaultWriterError.unexpectedSidecar(record.sidecarRelativePath)
        }
        return sidecar
    }

    /// Under the lock: reads the item as it is now, applies `change`, and writes the sidecar, then
    /// the index. A sidecar that cannot be read is never overwritten.
    private func update(itemID: UUID, _ change: (inout Sidecar) throws -> Void) throws {
        try serialized {
            let record = try requireIndexRecord(itemID: itemID)
            _ = try apply(change, to: record, onDisk: try sidecarOnDisk(of: record))
        }
    }

    private func requireIndexRecord(itemID: UUID) throws -> ItemRecord {
        guard let record = try indexRecord(itemID: itemID) else {
            throw CocoaError(.fileNoSuchFile,
                             userInfo: [NSLocalizedDescriptionKey: "This item is no longer in the vault index."])
        }
        return record
    }

    /// Changes the file's version when there is one, the row's otherwise, and writes the sidecar
    /// and then the index. Nothing is written when the file and the row already say what `change`
    /// produces. Call with the lock held.
    ///
    /// Every later write starts from the file, so a change left in the file after its index write
    /// failed would take effect with the next one, a trash with its old date, after the owner was
    /// told it failed. Unless told otherwise, the file is put back as it was first.
    private func apply(_ change: (inout Sidecar) throws -> Void, to record: ItemRecord,
                       onDisk: Sidecar?, undoingOnIndexFailure undo: Bool = true) throws -> Sidecar {
        var sidecar = onDisk ?? record.sidecar
        try change(&sidecar)
        guard sidecar != onDisk || sidecar != record.sidecar else { return sidecar }
        let sidecarURL = layout.root.appendingPathComponent(record.sidecarRelativePath)
        // The bytes, not a re-encoding: they may hold fields this version does not know.
        var previousFile: Data?
        if onDisk != nil {
            previousFile = try Data(contentsOf: sidecarURL)
        }
        try SidecarCodec.encode(sidecar).write(to: sidecarURL, options: .atomic)
        do {
            try database.upsert(sidecar, sidecarRelativePath: record.sidecarRelativePath)
        } catch let indexError {
            guard undo else { throw indexError }
            do {
                if let previousFile {
                    try previousFile.write(to: sidecarURL, options: .atomic)
                } else {
                    try FileManager.default.removeItem(at: sidecarURL)
                }
            } catch {
                throw VaultWriterError.sidecarAheadOfIndex(indexError.localizedDescription)
            }
            throw indexError
        }
        return sidecar
    }

    /// The existing item for the asset, taken out of Recently Deleted if it was there: importing
    /// it again means keeping it. Nil when the asset is not in the vault. Call with the lock held.
    private func keepExisting(photosLocalIdentifier: String) throws -> Sidecar? {
        guard let existing = try database.item(photosLocalIdentifier: photosLocalIdentifier) else { return nil }
        guard existing.sidecar.trashedAt != nil else { return existing.sidecar }
        return try apply({ $0.trashedAt = nil }, to: existing, onDisk: try sidecarOnDisk(of: existing))
    }

    /// Returns false when there was nothing to purge: with `now`, the item is not trashed or not
    /// expired. Without `now` an untrashed item throws. `others` is the index the record came from.
    private func purgeLocked(_ record: ItemRecord, others: [ItemRecord], expiredAt now: Date?) throws -> Bool {
        let onDisk = try sidecarOnDisk(of: record)
        let current = onDisk ?? record.sidecar
        // Both must say trashed: a restore whose index write failed leaves the row trashed but
        // the file not, and the file is the one to believe.
        guard let trashedAt = current.trashedAt, record.sidecar.trashedAt != nil else {
            if let onDisk, onDisk != record.sidecar {
                try? database.upsert(onDisk, sidecarRelativePath: record.sidecarRelativePath)
            }
            if now != nil { return false }
            throw VaultWriterError.notTrashed
        }
        if let now, !TrashPolicy.isExpired(trashedAt: trashedAt, now: now) {
            return false
        }

        // A master named only by the index's copy may still exist if the file was rewritten
        // after the row, so both lists are removed.
        let masters = try ownMasters(of: current.renditions + record.sidecar.renditions, record: record,
                                     onDisk: onDisk, others: others)
        let sidecarURL = try ownSidecar(of: record)
        let fileManager = FileManager.default
        for master in masters {
            try fileManager.removeItem(at: master)
        }
        if let sidecarURL {
            try fileManager.removeItem(at: sidecarURL)
        }
        try database.delete(itemID: record.sidecar.itemID)
        return true
    }

    /// The masters of `renditions` that exist, checked as a whole before anything is deleted.
    /// Sidecars can be edited in Files, so a name could point at another item's master, at a
    /// sidecar, or at a folder, which `removeItem` would empty. A name passes only if it has the
    /// exact shape the layout gives this item's master for that role, is not a sidecar, is a
    /// regular file (not a folder or a link), and no other item in the index lists it.
    private func ownMasters(of renditions: [Rendition], record: ItemRecord, onDisk: Sidecar?,
                            others: [ItemRecord]) throws -> [URL] {
        var roles: [String: Set<RenditionRole>] = [:]
        for rendition in renditions {
            roles[rendition.masterFilename, default: []].insert(rendition.role)
        }
        let itemID = record.sidecar.itemID
        // The owner may have renamed `originalFilename`; either version's base name still holds
        // this item's ID.
        let stems = Set([record.sidecar, onDisk].compactMap { $0 }.map {
            layout.baseName(originalFilename: $0.originalFilename, itemID: itemID)
        })
        let claimed = claimedMasterPaths(in: others, except: itemID)
        var found: [URL] = []
        for (name, nameRoles) in roles.sorted(by: { $0.key < $1.key }) {
            guard let url = layout.masterURL(named: name, besideSidecarAt: record.sidecarRelativePath) else {
                throw VaultWriterError.outsideVault(name)
            }
            let shaped = stems.contains { stem in
                nameRoles.contains { VaultLayout.isMasterName(name, stem: stem, role: $0) }
            }
            guard !name.lowercased().hasSuffix(".json"), shaped,
                  !claimed.contains(Self.pathKey(url))
            else {
                throw VaultWriterError.notOwnFile(name)
            }
            guard let type = try fileType(at: url) else { continue }
            guard type == .typeRegular else { throw VaultWriterError.notOwnFile(name) }
            found.append(url)
        }
        return found
    }

    /// The masters that items other than `itemID` list, as `pathKey`s.
    private func claimedMasterPaths(in records: [ItemRecord], except itemID: UUID) -> Set<String> {
        var claimed = Set<String>()
        for other in records where other.sidecar.itemID != itemID {
            for rendition in other.sidecar.renditions {
                if let url = layout.masterURL(named: rendition.masterFilename,
                                              besideSidecarAt: other.sidecarRelativePath) {
                    claimed.insert(Self.pathKey(url))
                }
            }
        }
        return claimed
    }

    /// Lowercased: a case-insensitive volume would treat two spellings as one file.
    private static func pathKey(_ url: URL) -> String {
        url.standardizedFileURL.path.lowercased()
    }

    /// The item's sidecar file, or nil when it is already gone.
    private func ownSidecar(of record: ItemRecord) throws -> URL? {
        let url = layout.root.appendingPathComponent(record.sidecarRelativePath)
        guard let type = try fileType(at: url) else { return nil }
        guard type == .typeRegular, url.pathExtension.lowercased() == "json" else {
            throw VaultWriterError.notOwnFile(record.sidecarRelativePath)
        }
        return url
    }

    /// Nil when nothing is there. attributesOfItem does not follow a link, so a link is seen as
    /// a link. Something there whose type cannot be read throws: skipping it would leave a file
    /// behind with its record gone.
    private func fileType(at url: URL) throws -> FileAttributeType? {
        let fileManager = FileManager.default
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else {
            if fileManager.fileExists(atPath: url.path) {
                throw VaultWriterError.notOwnFile(url.lastPathComponent)
            }
            return nil
        }
        guard let type = attributes[.type] as? FileAttributeType else {
            throw VaultWriterError.notOwnFile(url.lastPathComponent)
        }
        return type
    }

    private func install(staged: URL, sha256: String, fileExtension: String, rendition: Rendition,
                         into base: Sidecar, previous: ItemRecord?) throws -> Sidecar {
        let fileManager = FileManager.default
        var sidecar = base
        var rendition = rendition
        let masterURL = layout.masterURL(for: sidecar, role: rendition.role, fileExtension: fileExtension)
        rendition.masterFilename = masterURL.lastPathComponent

        let replacedIndex = sidecar.renditions.firstIndex { $0.role == rendition.role }
        let replacedRendition = replacedIndex.map { sidecar.renditions[$0] }
        // A new master must not erase that the original is gone: that fact is what keeps
        // `remove` from deleting the only copy. Deleting the asset takes every role with it, so
        // an added rendition inherits it from the others.
        if let replacedIndex {
            let replaced = sidecar.renditions[replacedIndex]
            rendition.originalDeletedAt = rendition.originalDeletedAt ?? replaced.originalDeletedAt
            // A backup is of one original; after an edit in Photos the hash differs and the old
            // backup no longer covers it.
            if rendition.originalBackup == nil, let backup = replaced.originalBackup,
               backup.sha256.lowercased() == rendition.originalSHA256.lowercased() {
                rendition.originalBackup = backup
            }
            sidecar.renditions[replacedIndex] = rendition
        } else {
            rendition.originalDeletedAt = rendition.originalDeletedAt
                ?? sidecar.renditions.compactMap(\.originalDeletedAt).min()
            sidecar.renditions.append(rendition)
        }

        let sidecarURL = layout.sidecarURL(for: sidecar)
        let relativePath = try self.relativePath(of: sidecarURL)
        try fileManager.createDirectory(at: sidecarURL.deletingLastPathComponent(),
                                        withIntermediateDirectories: true)

        let setAside = try moveAside(at: masterURL, role: rendition.role, itemID: sidecar.itemID,
                                    previous: previous)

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
                try? fileManager.moveItem(at: setAside.url, to: masterURL)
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

        if let setAside, setAside.isReplacedMaster {
            try? fileManager.removeItem(at: setAside.url)
        } else if let previous, let replacedRendition {
            removeReplacedMaster(replacedRendition, of: previous, keeping: sidecar, sidecarRelativePath: relativePath)
        }
        return sidecar
    }

    private struct SetAside {
        var url: URL
        /// The master of the rendition being replaced, deleted once the new item is in place.
        /// Anything else stays in staging.
        var isReplacedMaster: Bool
    }

    /// Moves a file already at the new master's path into staging. The master being replaced waits
    /// there until the new item is fully in place. Anything else no sidecar of this item names,
    /// such as a master a crash left before its sidecar was written, would make every retry fail
    /// on "file exists"; it is kept there and never deleted. A folder, a link, or a file another
    /// item or another rendition names throws, with nothing moved.
    private func moveAside(at masterURL: URL, role: RenditionRole, itemID: UUID,
                          previous: ItemRecord?) throws -> SetAside? {
        guard let type = try fileType(at: masterURL) else { return nil }
        let name = masterURL.lastPathComponent
        guard type == .typeRegular else { throw VaultWriterError.masterPathTaken(name) }
        let key = Self.pathKey(masterURL)
        let others = try database.items()
        guard !claimedMasterPaths(in: others, except: itemID).contains(key) else {
            throw VaultWriterError.masterPathTaken(name)
        }
        var isReplacedMaster = false
        if let previous {
            for named in previous.sidecar.renditions {
                guard let url = layout.masterURL(named: named.masterFilename,
                                                 besideSidecarAt: previous.sidecarRelativePath),
                      Self.pathKey(url) == key else { continue }
                guard named.role == role else { throw VaultWriterError.masterPathTaken(name) }
                if Self.isSameFile(url, masterURL) == true {
                    isReplacedMaster = true
                }
            }
        }
        let aside = stagingRoot.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try FileManager.default.moveItem(at: masterURL, to: aside)
        return SetAside(url: aside, isReplacedMaster: isReplacedMaster)
    }

    /// The sidecar names the replaced master and can be edited in Files, so it is deleted only when
    /// it passes the checks a purge makes, beside the sidecar it was listed in, and is not a file
    /// the new sidecar names. Anything else is left where it is, and the vault scan lists it.
    private func removeReplacedMaster(_ replaced: Rendition, of previous: ItemRecord, keeping sidecar: Sidecar,
                                      sidecarRelativePath: String) {
        guard previous.sidecarRelativePath == sidecarRelativePath,
              let others = try? database.items(),
              let masters = try? ownMasters(of: [replaced], record: previous, onDisk: nil, others: others)
        else { return }
        let kept = sidecar.renditions.compactMap { rendition in
            layout.masterURL(named: rendition.masterFilename, besideSidecarAt: sidecarRelativePath)
        }
        for master in masters {
            // Unless the two are known to be different files, a spelling that differs only in
            // case may be the new master itself.
            let isKept = kept.contains { url in
                Self.pathKey(url) == Self.pathKey(master) && Self.isSameFile(url, master) != false
            }
            if !isKept {
                try? FileManager.default.removeItem(at: master)
            }
        }
    }

    /// Whether two paths reach one file, as two spellings do on a case-insensitive volume. Nil when
    /// either cannot be looked at.
    private static func isSameFile(_ first: URL, _ second: URL) -> Bool? {
        if first.standardizedFileURL.path == second.standardizedFileURL.path { return true }
        let fileManager = FileManager.default
        guard let a = try? fileManager.attributesOfItem(atPath: first.path),
              let b = try? fileManager.attributesOfItem(atPath: second.path),
              let aVolume = a[.systemNumber] as? NSNumber, let bVolume = b[.systemNumber] as? NSNumber,
              let aFile = a[.systemFileNumber] as? NSNumber, let bFile = b[.systemFileNumber] as? NSNumber
        else { return nil }
        return aVolume == bVolume && aFile == bFile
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

/// The index and the vault's files as one scan saw them.
struct VaultSnapshot {
    /// Read before the files, so an item committed during the scan cannot look as if its sidecar
    /// were missing.
    var indexed: Result<[ItemRecord], Error>
    /// Every item ID either read of the index held, the second taken after the files so that an
    /// item committed during the scan does not look missing from the index. Nil when it could
    /// not be read.
    var indexedItemIDs: Set<UUID>?
    var undecodableCount: Int
    var report: VaultScanReport

    static func take(layout: VaultLayout, database: GalleryDatabase) throws -> VaultSnapshot {
        let indexed = Result { try database.items() }
        let undecodable = (try? database.undecodableItemCount()) ?? 0
        let report = try VaultScanner.scan(layout: layout)
        var ids: Set<UUID>?
        if case .success(let before) = indexed, let after = try? database.items() {
            ids = Set((before + after).map(\.sidecar.itemID))
        }
        return VaultSnapshot(indexed: indexed, indexedItemIDs: ids, undecodableCount: undecodable, report: report)
    }
}
