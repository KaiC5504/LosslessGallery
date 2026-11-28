import Foundation

public struct ScannedSidecar: Codable, Equatable, Sendable {
    /// Relative to the vault root, always with "/" separators.
    public var relativePath: String
    public var sidecar: Sidecar

    public init(relativePath: String, sidecar: Sidecar) {
        self.relativePath = relativePath
        self.sidecar = sidecar
    }
}

public struct VaultScanReport: Codable, Equatable, Sendable {
    public var sidecars: [ScannedSidecar]
    /// "<sidecar path>#<role>"
    public var missingMasters: [String]
    /// "<sidecar path>#<role>"
    public var sizeMismatches: [String]
    /// Files that no readable sidecar references and that are not sidecars themselves.
    public var orphanFiles: [String]
    public var unreadableSidecars: [String]

    public init(
        sidecars: [ScannedSidecar] = [],
        missingMasters: [String] = [],
        sizeMismatches: [String] = [],
        orphanFiles: [String] = [],
        unreadableSidecars: [String] = []
    ) {
        self.sidecars = sidecars
        self.missingMasters = missingMasters
        self.sizeMismatches = sizeMismatches
        self.orphanFiles = orphanFiles
        self.unreadableSidecars = unreadableSidecars
    }

    /// Readable sidecars whose item has no row in an index holding `indexedItemIDs`: the vault
    /// has them, but the library does not show them until the index is rebuilt.
    public func sidecars(missingFrom indexedItemIDs: Set<UUID>) -> [ScannedSidecar] {
        sidecars.filter { !indexedItemIDs.contains($0.sidecar.itemID) }
    }
}

public enum VaultScanner {
    public static func scan(layout: VaultLayout) throws -> VaultScanReport {
        let files = try regularFiles(under: layout.root)
        var report = VaultScanReport()
        var referenced = Set<String>()

        for path in files where isSidecar(path) {
            guard let data = try? Data(contentsOf: layout.root.appendingPathComponent(path)),
                  let sidecar = try? SidecarCodec.decode(data)
            else {
                report.unreadableSidecars.append(path)
                continue
            }
            report.sidecars.append(ScannedSidecar(relativePath: path, sidecar: sidecar))

            let folder = path.lastIndex(of: "/").map { String(path[...$0]) } ?? ""
            for rendition in sidecar.renditions {
                let masterPath = folder + rendition.masterFilename
                referenced.insert(masterPath)
                let problem = "\(path)#\(rendition.role.rawValue)"
                guard let size = fileSize(layout.root.appendingPathComponent(masterPath)) else {
                    report.missingMasters.append(problem)
                    continue
                }
                if size != rendition.masterSize {
                    report.sizeMismatches.append(problem)
                }
            }
        }

        report.orphanFiles = files.filter {
            !isSidecar($0) && !referenced.contains($0) && lastComponent($0) != ".DS_Store"
        }
        return report
    }

    private static func isSidecar(_ path: String) -> Bool {
        path.lowercased().hasSuffix(".json")
    }

    private static func lastComponent(_ path: String) -> Substring {
        path.split(separator: "/").last ?? ""
    }

    /// Relative paths, sorted so reports do not depend on directory order. A vault that has not
    /// been created yet is simply empty.
    private static func regularFiles(under root: URL) throws -> [String] {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return [] }

        var files: [String] = []
        for entry in try fileManager.subpathsOfDirectory(atPath: root.path) {
            #if os(Windows)
            let path = entry.replacingOccurrences(of: "\\", with: "/")
            #else
            let path = entry
            #endif
            let url = root.appendingPathComponent(path)
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                files.append(path)
            }
        }
        return files.sorted()
    }

    private static func fileSize(_ url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        if let size = attributes[.size] as? NSNumber { return size.int64Value }
        if let size = attributes[.size] as? UInt64 { return Int64(size) }
        return nil
    }
}
