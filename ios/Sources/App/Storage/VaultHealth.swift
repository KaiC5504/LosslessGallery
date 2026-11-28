import Combine
import Foundation
import GalleryCore
import GalleryStore

struct VaultHealthActivity: Equatable {
    var title: String
    /// Nil while the amount of work is not known.
    var fraction: Double?
}

struct VaultCheckOutcome: Equatable {
    enum Kind: Equatable {
        case scan, fullCheck, rebuild
    }

    var kind: Kind
    var finishedAt: Date
    var itemCount: Int
    var fileCount: Int
}

/// What `rebuildIndex` would do, for the confirmation.
struct RebuildPlan: Equatable {
    /// Readable sidecars in the vault: each one's row is added or refreshed.
    var sidecarCount: Int
}

enum VaultHealthError: LocalizedError {
    case busy

    var errorDescription: String? {
        "The vault is already being checked. Try again when that has finished."
    }
}

/// Says what is wrong with the vault, one plain sentence per problem. It only reads: no file in
/// the vault is deleted, moved or repaired here. The one thing it writes is the index, and only
/// in `rebuildIndex`.
@MainActor
final class VaultHealth: ObservableObject {
    @Published private(set) var problems: [String] = []
    @Published private(set) var activity: VaultHealthActivity?
    @Published private(set) var lastCheck: VaultCheckOutcome?

    private let layout: VaultLayout
    private let database: GalleryDatabase

    init(layout: VaultLayout, database: GalleryDatabase) {
        self.layout = layout
        self.database = database
    }

    /// Missing masters, wrong sizes, unreadable sidecars, files no sidecar names, and items in the
    /// vault or the index but not both, without reading the masters themselves. Through `vault`
    /// the scan holds the writer's lock, so it cannot catch a purge or a commit half done; without
    /// it, it can, so only the launch scan, which runs after the launch purge, leaves it out.
    func scan(through vault: VaultWriter? = nil) async {
        guard activity == nil else { return }
        activity = VaultHealthActivity(title: "Scanning the vault…")
        defer { activity = nil }
        let layout = self.layout
        let database = self.database
        do {
            let found = try await Task.detached(priority: .utility) { () throws -> ScanFindings in
                try VaultCheck.scan(layout, comparingWith: database, through: vault)
            }.value
            problems = found.problems
            lastCheck = VaultCheckOutcome(kind: .scan, finishedAt: Date(),
                                          itemCount: found.report.sidecars.count, fileCount: found.fileCount)
        } catch {
            problems = [VaultCheck.vaultUnreadable(error)]
            lastCheck = nil
        }
    }

    /// Everything `scan` finds, plus every master whose contents no longer match its checksum.
    func checkEveryMaster(through vault: VaultWriter? = nil) async {
        guard activity == nil else { return }
        activity = VaultHealthActivity(title: "Scanning the vault…")
        defer { activity = nil }
        let layout = self.layout
        let database = self.database
        let found: ScanFindings
        do {
            found = try await Task.detached(priority: .userInitiated) { () throws -> ScanFindings in
                try VaultCheck.scan(layout, comparingWith: database, through: vault)
            }.value
        } catch {
            problems = [VaultCheck.vaultUnreadable(error)]
            lastCheck = nil
            return
        }

        activity = VaultHealthActivity(title: "Checking every file…", fraction: 0)
        let (fractions, reporter) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let hashing = Task.detached(priority: .userInitiated) { () -> HashFindings in
            defer { reporter.finish() }
            return VaultCheck.hashMasters(in: found.report, layout: layout) { reporter.yield($0) }
        }
        for await fraction in fractions {
            activity?.fraction = fraction
        }
        let hashed = await hashing.value
        problems = found.problems + hashed.problems
        lastCheck = VaultCheckOutcome(kind: .fullCheck, finishedAt: Date(),
                                      itemCount: found.report.sidecars.count, fileCount: hashed.checkedCount)
    }

    /// Scans, publishing the result exactly as `scan` does, and says what a rebuild would do. Nil
    /// when another operation is running or the vault could not be read (then in `problems`).
    func planRebuild(through vault: VaultWriter? = nil) async -> RebuildPlan? {
        guard activity == nil else { return nil }
        await scan(through: vault)
        guard let lastCheck else { return nil }
        return RebuildPlan(sidecarCount: lastCheck.itemCount)
    }

    /// Adds or refreshes the index row of every readable sidecar in the vault and removes nothing:
    /// a row whose sidecar is gone or unreadable holds the only copy left of that metadata. The
    /// writer scans and merges in one hold of its lock.
    func rebuildIndex(through vault: VaultWriter) async throws {
        guard activity == nil else { throw VaultHealthError.busy }
        activity = VaultHealthActivity(title: "Rebuilding the index…")
        defer { activity = nil }
        let layout = self.layout
        let found = try await Task.detached(priority: .userInitiated) { () throws -> ScanFindings in
            try VaultCheck.findings(in: vault.rebuildIndex(), layout: layout)
        }.value
        // Nothing was removed, so what the scan said about rows without a sidecar still holds.
        problems = found.problems
        lastCheck = VaultCheckOutcome(kind: .rebuild, finishedAt: Date(),
                                      itemCount: found.report.sidecars.count, fileCount: found.fileCount)
    }
}

private struct ScanFindings: Sendable {
    var report: VaultScanReport
    var problems: [String]

    var fileCount: Int {
        report.sidecars.reduce(0) { $0 + $1.sidecar.renditions.count }
    }
}

private struct HashFindings: Sendable {
    var problems: [String]
    var checkedCount: Int
}

/// Outside `VaultHealth` so that none of it is main-actor isolated: it reads whole files.
private enum VaultCheck {
    private static let chunkSize = 4 << 20

    static func scan(_ layout: VaultLayout, comparingWith database: GalleryDatabase,
                     through vault: VaultWriter?) throws -> ScanFindings {
        let snapshot: VaultSnapshot
        if let vault {
            snapshot = try vault.scanVault()
        } else {
            snapshot = try VaultSnapshot.take(layout: layout, database: database)
        }
        return findings(in: snapshot, layout: layout)
    }

    static func findings(in snapshot: VaultSnapshot, layout: VaultLayout) -> ScanFindings {
        let report = snapshot.report
        let undecodable = snapshot.undecodableCount
        var problems = fileProblems(in: report, layout: layout)
        switch snapshot.indexed {
        case .success(let records):
            problems += indexProblems(records, report: report)
        case .failure(let error):
            problems.append("The library index could not be read, so it was not compared with the vault. "
                            + error.localizedDescription)
        }
        if let ids = snapshot.indexedItemIDs, let line = rowlessLine(report.sidecars(missingFrom: ids)) {
            problems.append(line)
        }
        if undecodable == 1 {
            problems.append("1 entry in the library index cannot be read by this version of the app, so it is "
                            + "not shown. It is kept as it is.")
        } else if undecodable > 1 {
            problems.append("\(undecodable) entries in the library index cannot be read by this version of the "
                            + "app, so they are not shown. They are kept as they are.")
        }
        return ScanFindings(report: report, problems: problems)
    }

    static func hashMasters(in report: VaultScanReport, layout: VaultLayout,
                            progress: (Double) -> Void) -> HashFindings {
        // Already reported, and a file of the wrong size cannot match its checksum anyway.
        let skipped = Set(report.missingMasters).union(report.sizeMismatches)
        var targets: [(entry: ScannedSidecar, rendition: Rendition)] = []
        for entry in report.sidecars {
            for rendition in entry.sidecar.renditions where !skipped.contains(problemKey(entry, rendition)) {
                targets.append((entry, rendition))
            }
        }
        let totalBytes = max(1, targets.reduce(Int64(0)) { $0 + max(0, $1.rendition.masterSize) })
        var doneBytes: Int64 = 0
        var reported = 0.0
        var problems: [String] = []
        for target in targets {
            let path = masterPath(target.entry, target.rendition)
            let subject = fileSubject(target.entry, target.rendition)
            do {
                let digest = try sha256(of: layout.root.appendingPathComponent(path)) { count in
                    doneBytes += Int64(count)
                    let fraction = min(1, Double(doneBytes) / Double(totalBytes))
                    if fraction - reported >= 0.005 {
                        reported = fraction
                        progress(fraction)
                    }
                }
                if digest != target.rendition.masterSHA256 {
                    problems.append("\(subject) is damaged: its contents no longer match its checksum (\(path)).")
                }
            } catch {
                problems.append("\(subject) could not be read (\(path)). \(error.localizedDescription)")
            }
        }
        progress(1)
        return HashFindings(problems: problems, checkedCount: targets.count)
    }

    static func vaultUnreadable(_ error: Error) -> String {
        "The vault folder could not be read. \(error.localizedDescription)"
    }

    private static func fileProblems(in report: VaultScanReport, layout: VaultLayout) -> [String] {
        let missing = Set(report.missingMasters)
        let wrongSize = Set(report.sizeMismatches)
        var described = Set<String>()
        var problems: [String] = []
        for entry in report.sidecars {
            for rendition in entry.sidecar.renditions {
                let key = problemKey(entry, rendition)
                let path = masterPath(entry, rendition)
                if missing.contains(key) {
                    problems.append("\(fileSubject(entry, rendition)) is missing (\(path)).")
                } else if wrongSize.contains(key) {
                    problems.append(sizeProblem(entry, rendition, path: path, layout: layout))
                } else {
                    continue
                }
                described.insert(key)
            }
        }
        // A problem the scanner reported must be shown even if it could not be matched above.
        for key in report.missingMasters where !described.contains(key) {
            problems.append("A file is missing (\(key)).")
        }
        for key in report.sizeMismatches where !described.contains(key) {
            problems.append("A file is not the size its sidecar records (\(key)).")
        }
        problems += report.unreadableSidecars.map { "A sidecar cannot be read (\($0))." }
        if !report.orphanFiles.isEmpty {
            let count = report.orphanFiles.count
            problems.append((count == 1 ? "1 file in the vault is" : "\(count) files in the vault are")
                            + " not named by any readable sidecar, so the library does not show "
                            + (count == 1 ? "it" : "them") + " (" + listed(report.orphanFiles) + "). "
                            + (count == 1 ? "It was" : "They were") + " left as they are.")
        }
        return problems
    }

    /// Items the vault holds but the index does not, which the library cannot show.
    private static func rowlessLine(_ sidecars: [ScannedSidecar]) -> String? {
        guard !sidecars.isEmpty else { return nil }
        let names = listed(sidecars.map(\.sidecar.originalFilename))
        return sidecars.count == 1
            ? "1 video in the vault is missing from the library (\(names)). Rebuild index brings it back."
            : "\(sidecars.count) videos in the vault are missing from the library (\(names)). "
                + "Rebuild index brings them back."
    }

    /// The first few, so a long list does not fill the banner.
    private static func listed(_ items: [String]) -> String {
        let shown = 3
        guard items.count > shown else { return items.joined(separator: ", ") }
        return items.prefix(shown).joined(separator: ", ") + " and \(items.count - shown) more"
    }

    private static func indexProblems(_ records: [ItemRecord], report: VaultScanReport) -> [String] {
        let onDisk = Set(report.sidecars.map(\.sidecar.itemID))
        let unreadable = Set(report.unreadableSidecars)
        return records.compactMap { record in
            guard !onDisk.contains(record.sidecar.itemID),
                  !unreadable.contains(record.sidecarRelativePath) else { return nil }
            return "\(record.sidecar.originalFilename) is in the library, but its sidecar is missing "
                + "(\(record.sidecarRelativePath))."
        }
    }

    private static func sizeProblem(_ entry: ScannedSidecar, _ rendition: Rendition, path: String,
                                    layout: VaultLayout) -> String {
        let subject = fileSubject(entry, rendition)
        let url = layout.root.appendingPathComponent(path)
        guard let found = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            return "\(subject) is not the size its sidecar records (\(path))."
        }
        var actual = byteText(Int64(found))
        var expected = byteText(rendition.masterSize)
        if actual == expected {
            // Rounded, the two sizes read the same, which would look like no difference at all.
            actual = "\(Int64(found).formatted()) bytes"
            expected = "\(rendition.masterSize.formatted()) bytes"
        }
        return "\(subject) is \(actual) but should be \(expected) (\(path))."
    }

    private static func sha256(of url: URL, onChunk: (Int) -> Void) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var stream = SHA256Stream()
        while true {
            let read = try autoreleasepool { try handle.read(upToCount: chunkSize) }
            guard let chunk = read, !chunk.isEmpty else { break }
            stream.update(chunk)
            onChunk(chunk.count)
        }
        return stream.finalizeHex()
    }

    /// The form `VaultScanReport` uses for missing masters and size mismatches.
    private static func problemKey(_ entry: ScannedSidecar, _ rendition: Rendition) -> String {
        "\(entry.relativePath)#\(rendition.role.rawValue)"
    }

    private static func masterPath(_ entry: ScannedSidecar, _ rendition: Rendition) -> String {
        let path = entry.relativePath
        let folder = path.lastIndex(of: "/").map { String(path[...$0]) } ?? ""
        return folder + rendition.masterFilename
    }

    private static func fileSubject(_ entry: ScannedSidecar, _ rendition: Rendition) -> String {
        let name = entry.sidecar.originalFilename
        return rendition.role == .edited ? "The edited file for \(name)" : "The file for \(name)"
    }

    private static func byteText(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
