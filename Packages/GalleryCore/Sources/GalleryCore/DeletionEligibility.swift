import Foundation

public struct DeletionFacts: Sendable {
    public var assetExists: Bool
    public var assetModifiedAt: Date?
    public var assetHasEdit: Bool
    public var masterExists: [RenditionRole: Bool]
    public var masterHashMatches: [RenditionRole: Bool]

    public init(
        assetExists: Bool,
        assetModifiedAt: Date?,
        assetHasEdit: Bool,
        masterExists: [RenditionRole: Bool],
        masterHashMatches: [RenditionRole: Bool]
    ) {
        self.assetExists = assetExists
        self.assetModifiedAt = assetModifiedAt
        self.assetHasEdit = assetHasEdit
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
    /// `masterHashMatches` counts as missing or damaged, and an unknown modification date as
    /// changed. Deleting the asset also deletes its unedited original, so a copy of that must exist.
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
        guard let modified = facts.assetModifiedAt,
              !s.renditions.contains(where: { rendition in
                  guard let verifiedAt = rendition.verification?.verifiedAt else { return false }
                  return modified > verifiedAt
              }) else {
            return .blocked("changed in Photos since it was verified")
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

    /// An untouched master needs no verification only while its hash still equals the original's.
    private static func isVerified(_ rendition: Rendition) -> Bool {
        if rendition.level == .untouched {
            return rendition.masterSHA256 == rendition.originalSHA256
        }
        return rendition.verification?.passed == true
    }
}
