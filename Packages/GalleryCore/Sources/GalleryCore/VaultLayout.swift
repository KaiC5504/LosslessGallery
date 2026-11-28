import Foundation

public struct VaultLayout: Sendable {
    /// .../Documents/Vault
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// root/2026/2026-06 for the capture date in UTC, or root/undated.
    public func folder(for captureDate: Date?) -> URL {
        guard let captureDate else {
            return root.appendingPathComponent("undated", isDirectory: true)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = calendar.dateComponents([.year, .month], from: captureDate)
        let year = String(format: "%04ld", parts.year!)
        let month = String(format: "%02ld", parts.month!)
        return root
            .appendingPathComponent(year, isDirectory: true)
            .appendingPathComponent("\(year)-\(month)", isDirectory: true)
    }

    public func baseName(originalFilename: String, itemID: UUID) -> String {
        var stem = originalFilename
        if let dot = stem.lastIndex(of: "."), dot != stem.startIndex {
            stem = String(stem[..<dot])
        }
        var safe = String(stem.prefix(Self.maxStemLength).map(Self.sanitized))
        // A leading dot would hide the file in the Files app.
        if safe.hasPrefix(".") {
            safe = "_" + safe.dropFirst()
        }
        return "\(safe)-\(itemID.uuidString.lowercased().prefix(8))"
    }

    public func sidecarURL(for s: Sidecar) -> URL {
        folder(for: s.captureDate)
            .appendingPathComponent(baseName(originalFilename: s.originalFilename, itemID: s.itemID))
            .appendingPathExtension("json")
    }

    public func masterURL(for s: Sidecar, role: RenditionRole, fileExtension: String) -> URL {
        let base = baseName(originalFilename: s.originalFilename, itemID: s.itemID)
        let name = role == .edited ? "\(base).edited" : base
        return folder(for: s.captureDate)
            .appendingPathComponent(name)
            .appendingPathExtension(fileExtension)
    }

    /// Where a rendition's master is, given the sidecar's path relative to the root. Sidecars
    /// can be edited in Files, so a name that would reach outside the folder gives nil.
    public func masterURL(named masterFilename: String, besideSidecarAt sidecarRelativePath: String) -> URL? {
        let name = masterFilename
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        return root.appendingPathComponent(sidecarRelativePath)
            .deletingLastPathComponent()
            .appendingPathComponent(name)
    }

    /// Whether `name` has the shape `masterURL(for:role:fileExtension:)` gives an item whose base
    /// name is `stem`: `<stem>.<ext>` for the original and `<stem>.edited.<ext>` for the edit, the
    /// extension ASCII letters and digits. "Contains the stem" would also pass another item whose
    /// name embeds this one's, such as a vault master exported and imported back into Photos.
    public static func isMasterName(_ name: String, stem: String, role: RenditionRole) -> Bool {
        let prefix = role == .edited ? "\(stem).edited." : "\(stem)."
        guard name.hasPrefix(prefix) else { return false }
        let fileExtension = name.dropFirst(prefix.count)
        return !fileExtension.isEmpty && fileExtension.unicodeScalars.allSatisfy {
            $0.isASCII && CharacterSet.alphanumerics.contains($0)
        }
    }

    private static let maxStemLength = 60

    private static func sanitized(_ c: Character) -> Character {
        guard c.unicodeScalars.count == 1, let scalar = c.unicodeScalars.first else { return "_" }
        switch scalar {
        case "A"..."Z", "a"..."z", "0"..."9", " ", "_", ".", "-": return c
        default: return "_"
        }
    }
}
