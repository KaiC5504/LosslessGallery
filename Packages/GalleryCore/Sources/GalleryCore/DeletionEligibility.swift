import Foundation

/// How the resource Photos holds now for a role compares with the one its renditions were made from.
public enum PhotosResourceMatch: Equatable, Sendable {
    case same
    case different
    case unknown
    /// Could not be read because Photos keeps the file in iCloud only. Counts as unknown.
    case onlyInICloud

    /// `renditions` are the item's renditions of one role; each must have been made from these bytes.
    public static func content(sha256: String?, renditions: [Rendition]) -> PhotosResourceMatch {
        guard let sha256, !renditions.isEmpty else { return .unknown }
        let current = sha256.lowercased()
        return renditions.allSatisfy { $0.originalSHA256.lowercased() == current } ? .same : .different
    }

    /// Cheap and one-sided: a different size proves a change, the same size proves nothing.
    public static func size(_ bytes: Int64?, renditions: [Rendition]) -> PhotosResourceMatch {
        guard let bytes, !renditions.isEmpty else { return .unknown }
        return renditions.allSatisfy { $0.originalSize == bytes } ? .same : .different
    }
}

public enum DeletionStage: Sendable {
    /// Offering items: only a resource known to differ blocks, since the last check reads each in full.
    case listing
    /// Right before Photos is asked: every resource must be shown to hold the bytes converted.
    case beforeDelete
}

public struct DeletionFacts: Sendable {
    public var stage: DeletionStage
    public var assetExists: Bool
    public var assetHasEdit: Bool
    public var photosResources: [RenditionRole: PhotosResourceMatch]
    public var masterExists: [RenditionRole: Bool]
    public var masterHashMatches: [RenditionRole: Bool]

    public init(
        stage: DeletionStage,
        assetExists: Bool,
        assetHasEdit: Bool,
        photosResources: [RenditionRole: PhotosResourceMatch],
        masterExists: [RenditionRole: Bool],
        masterHashMatches: [RenditionRole: Bool]
    ) {
        self.stage = stage
        self.assetExists = assetExists
        self.assetHasEdit = assetHasEdit
        self.photosResources = photosResources
        self.masterExists = masterExists
        self.masterHashMatches = masterHashMatches
    }
}

public enum Eligibility: Equatable, Sendable {
    case eligible
    /// The reason is shown to the owner.
    case blocked(String)
}

public enum DeletionEligibility {
    /// Anything the facts do not vouch for blocks: a role missing from `masterExists` or
    /// `masterHashMatches` counts as missing or damaged, and one missing from `photosResources` as
    /// unknown, which blocks before deleting. `photosResources[.edited]` only counts while Photos
    /// reports an edit. Photos' modification date is not used: iOS moves it
    /// with no change to the video. Deleting the asset also deletes its unedited original, so a
    /// copy of that must exist.
    public static func evaluate(_ s: Sidecar, facts: DeletionFacts) -> Eligibility {
        if s.trashedAt != nil {
            return .blocked("in Recently Deleted")
        }
        if !facts.assetExists {
            return .blocked("original is no longer in Photos")
        }
        if !s.renditions.contains(where: { $0.role == .original }) {
            return .blocked("original has not been converted")
        }
        if facts.assetHasEdit && !s.renditions.contains(where: { $0.role == .edited }) {
            return .blocked("edited version has not been converted")
        }
        if s.renditions.contains(where: { !isVerified($0) }) {
            return .blocked("not verified")
        }
        // An edit reverted in Photos no longer exists there to lose, so only the original's bytes
        // have to be the ones converted; the vault keeps the edited master.
        let resources = s.renditions
            .filter { facts.assetHasEdit || $0.role != .edited }
            .map { facts.photosResources[$0.role] ?? .unknown }
        if resources.contains(.different) {
            return .blocked("changed in Photos since it was converted — convert it again")
        }
        if facts.stage == .beforeDelete, resources.contains(.onlyInICloud) {
            return .blocked("its original is only in iCloud: open it in Photos to download it, then try again")
        }
        if facts.stage == .beforeDelete, resources.contains(.unknown) {
            return .blocked("its original could not be read from Photos")
        }
        if s.renditions.contains(where: { facts.masterExists[$0.role] != true }) {
            return .blocked("converted file is missing")
        }
        if s.renditions.contains(where: { facts.masterHashMatches[$0.role] != true }) {
            return .blocked("converted file is damaged")
        }
        if s.renditions.contains(where: { $0.originalDeletedAt != nil }) {
            return .blocked("already deleted")
        }
        return .eligible
    }

    /// `evaluate` judges the index row, but the sidecar file is the record of truth and every later
    /// write starts from it: a trash whose index write failed leaves the file trashed and the row
    /// not, and the next write would carry the old date into the row. So only a file that says
    /// exactly what the row says lets the original go.
    public static func agreement(indexed: Sidecar, file: SidecarFile) -> Eligibility {
        switch file {
        case .missing:
            return .blocked("its sidecar file is missing from the vault")
        case .unreadable:
            return .blocked("its sidecar file cannot be read")
        case .found(let onDisk):
            if onDisk.itemID != indexed.itemID {
                return .blocked("its sidecar file belongs to another item")
            }
            if onDisk.trashedAt != nil || indexed.trashedAt != nil {
                return .blocked("in Recently Deleted")
            }
            if onDisk != indexed {
                return .blocked("its sidecar file and the library index disagree (Rebuild index in Storage "
                                + "brings them level)")
            }
            return .eligible
        }
    }

    /// The backup that covers deleting the asset: every rendition needs one of its own original,
    /// because deleting the asset removes the edit along with the original. Nil otherwise.
    public static func backup(of s: Sidecar) -> BackupSummary? {
        guard !s.renditions.isEmpty else { return nil }
        var names: Set<String> = []
        var latest: Date?
        for rendition in s.renditions {
            guard let backup = rendition.originalBackup,
                  backup.sha256.lowercased() == rendition.originalSHA256.lowercased() else { return nil }
            names.insert(backup.pcName)
            latest = max(latest ?? backup.backedUpAt, backup.backedUpAt)
        }
        guard let latest else { return nil }
        return BackupSummary(pcNames: names.sorted(), backedUpAt: latest)
    }

    /// An untouched master needs no verification only while its hash still equals the original's.
    private static func isVerified(_ rendition: Rendition) -> Bool {
        if rendition.level == .untouched {
            return rendition.masterSHA256 == rendition.originalSHA256
        }
        return rendition.verification?.passed == true
    }
}

/// What reading an item's sidecar file found.
public enum SidecarFile: Equatable, Sendable {
    case missing
    case unreadable
    case found(Sidecar)
}

public struct BackupSummary: Equatable, Sendable {
    public var pcNames: [String]
    /// When the last of the renditions was backed up, so the whole item was covered from then on.
    public var backedUpAt: Date

    public init(pcNames: [String], backedUpAt: Date) {
        self.pcNames = pcNames
        self.backedUpAt = backedUpAt
    }

    public var pcText: String {
        pcNames.joined(separator: " and ")
    }
}
