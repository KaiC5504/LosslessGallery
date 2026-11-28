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
    /// After a rebuild: rows carried over from the old index because no readable sidecar exists.
    var keptFromIndex = 0
}

/// What `rebuildIndex` would do, for the confirmation.
struct RebuildPlan: Equatable {
    var sidecarCount: Int
    var keptFromIndex: Int
    /// False when the old index could not be read, so nothing from it can be kept.
    var indexReadable: Bool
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

    /// Missing masters, wrong sizes, unreadable sidecars and index items with no sidecar, without
    /// reading the masters themselves.
    func scan() async {
        guard activity == nil else { return }
        activity = VaultHealthActivity(title: "Scanning the vault…")
        defer { activity = nil }
        let layout = self.layout
        let database = self.database
        do {
            let found = try await Task.detached(priority: .utility) { () throws -> ScanFindings in
                try VaultCheck.scan(layout, comparingWith: database)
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
    func checkEveryMaster() async {
        guard activity == nil else { return }
        activity = VaultHealthActivity(title: "Scanning the vault…")
        defer { activity = nil }
        let layout = self.layout
        let database = self.database
        let found: ScanFindings
        do {
            found = try await Task.detached(priority: .userInitiated) { () throws -> ScanFindings in
                try VaultCheck.scan(layout, comparingWith: database)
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

    /// Scans (publishing the result like `scan`) and says what a rebuild would keep.
    func planRebuild() async throws -> RebuildPlan {
        guard activity == nil else { throw VaultHealthError.busy }
        activity = VaultHealthActivity(title: "Scanning the vault…")
        defer { activity = nil }
        let layout = self.layout
        let database = self.database
        let found = try await Task.detached(priority: .userInitiated) { () throws -> ScanFindings in
            try VaultCheck.scan(layout, comparingWith: database)
        }.value
        problems = found.problems
        lastCheck = VaultCheckOutcome(kind: .scan, finishedAt: Date(),
                                      itemCount: found.report.sidecars.count, fileCount: found.fileCount)
        return RebuildPlan(sidecarCount: found.report.sidecars.count,
                           keptFromIndex: VaultCheck.rowsWithoutSidecar(found).count,
                           indexReadable: found.indexed != nil)
    }

    /// Replaces the index with what the sidecars in the vault say. A row whose sidecar is missing
    /// or unreadable is kept as it was: its stored copy is the only one left of that metadata.
    func rebuildIndex() async throws {
        guard activity == nil else { throw VaultHealthError.busy }
        activity = VaultHealthActivity(title: "Rebuilding the index…")
        defer { activity = nil }
        let layout = self.layout
        let database = self.database
        let (found, kept) = try await Task.detached(priority: .userInitiated) { () throws -> (ScanFindings, Int) in
            let found = try VaultCheck.scan(layout, comparingWith: database)
            let kept = VaultCheck.rowsWithoutSidecar(found)
            try database.rebuildIndex(from: found.report.sidecars + kept)
            return (found, kept.count)
        }.value
        // The kept rows still lack a sidecar, so their sentences stay true; one saying the old
        // index was unreadable does not, now that it has been rewritten.
        problems = found.indexed == nil ? found.fileProblems : found.problems
        lastCheck = VaultCheckOutcome(kind: .rebuild, finishedAt: Date(),
                                      itemCount: found.report.sidecars.count, fileCount: found.fileCount,
                                      keptFromIndex: kept)
    }
}

private struct ScanFindings: Sendable {
    var report: VaultScanReport
    var fileProblems: [String]
    var indexProblems: [String]
    /// Nil when there was no index to compare with, or it could not be read.
    var indexed: [ItemRecord]?

    var problems: [String] { fileProblems + indexProblems }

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

    static func scan(_ layout: VaultLayout, comparingWith database: GalleryDatabase?) throws -> ScanFindings {
        // Read before the files, so an item committed during the scan cannot look orphaned.
        let indexed: Result<[ItemRecord], Error>? = database.map { index in Result { try index.items() } }
        let report = try VaultScanner.scan(layout: layout)
        var found = ScanFindings(report: report, fileProblems: fileProblems(in: report, layout: layout),
                                 indexProblems: [], indexed: nil)
        switch indexed {
        case .success(let records)?:
            found.indexed = records
            found.indexProblems = indexProblems(records, report: report)
        case .failure(let error)?:
            found.indexProblems = ["The library index could not be read, so it was not compared with the "
                                   + "vault. Rebuild index can make it again. \(error.localizedDescription)"]
        case nil:
            break
        }
        return found
    }

    /// Index rows with no readable sidecar in the vault, in the form `rebuildIndex(from:)` takes, so
    /// a rebuild writes them back unchanged instead of dropping them.
    static func rowsWithoutSidecar(_ found: ScanFindings) -> [ScannedSidecar] {
        let onDisk = Set(found.report.sidecars.map(\.sidecar.itemID))
        return (found.indexed ?? [])
            .filter { !onDisk.contains($0.sidecar.itemID) }
            .map { ScannedSidecar(relativePath: $0.sidecarRelativePath, sidecar: $0.sidecar) }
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
        return problems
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
