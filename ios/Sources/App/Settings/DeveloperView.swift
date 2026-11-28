import SwiftUI
import Photos
import GalleryCore
import GalleryStore

/// Device-test actions, present in every Phase 1 build.
struct DeveloperView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var running: String?
    @State private var result: String?

    var body: some View {
        List {
            Section {
                NavigationLink("Round-trip smallest video") {
                    RoundTripView()
                }
            }
            Section {
                Button("Import smallest video untouched") {
                    let videos = environment.photos.videos
                    let database = environment.database
                    let vault = environment.vault
                    run("Importing…") {
                        try await DeveloperActions.importSmallest(of: videos, database: database, vault: vault)
                    }
                }
                Button("Re-hash vault and compare") {
                    let layout = environment.layout
                    run("Hashing…") {
                        try await DeveloperActions.rehash(layout: layout)
                    }
                }
                Button("Clear thumbnail cache") {
                    do {
                        try environment.thumbnails.clearCache()
                        result = "Thumbnail cache cleared."
                    } catch {
                        result = error.localizedDescription
                    }
                }
                Button("Remove debug imports", role: .destructive) {
                    let database = environment.database
                    let vault = environment.vault
                    run("Removing…") {
                        try await DeveloperActions.removeDebugImports(database: database, vault: vault)
                    }
                }
            }
            .disabled(running != nil)

            if let running {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(running)
                    }
                }
            }
            if let result {
                Section("Result") {
                    Text(result)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle("Developer")
    }

    private func run(_ label: String, _ action: @escaping () async throws -> String) {
        running = label
        result = nil
        Task {
            do {
                result = try await action()
            } catch {
                result = error.localizedDescription
            }
            running = nil
        }
    }
}

/// Off the main actor: these read whole files.
private enum DeveloperActions {
    static func importSmallest(of videos: [PHAsset], database: GalleryDatabase,
                               vault: VaultWriter) async throws -> String {
        let imported = Set(try database.items().compactMap(\.sidecar.photosLocalIdentifier))
        let pick = try await SmallestConvertible.find(in: videos, excluding: imported)
        guard let asset = pick.asset else {
            return """
                Nothing imported: no convertible video on this iPhone that is not in the vault yet.
                \(videos.count) videos, \(imported.count) already imported, \(pick.notOnDevice) only in iCloud, \
                \(pick.special) staying in Photos, \(pick.unreadable) unreadable.
                """
        }
        let sidecar = try await vault.importUntouched(asset: asset)
        var lines = describe(sidecar)
        if let skipped = pick.skippedSummary {
            lines.append(skipped)
        }
        return lines.joined(separator: "\n")
    }

    static func rehash(layout: VaultLayout) async throws -> String {
        let report = try VaultScanner.scan(layout: layout)
        var matched = 0
        var problems: [String] = []
        for entry in report.sidecars {
            let folder = entry.relativePath.lastIndex(of: "/").map { String(entry.relativePath[...$0]) } ?? ""
            for rendition in entry.sidecar.renditions {
                try Task.checkCancellation()
                let path = folder + rendition.masterFilename
                let url = layout.root.appendingPathComponent(path)
                // Missing masters are already in the scanner's report.
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                if try SHA256Stream.hashFile(at: url) == rendition.masterSHA256 {
                    matched += 1
                } else {
                    problems.append("hash differs: \(path)")
                }
                if rendition.level == .untouched, rendition.originalSHA256 != rendition.masterSHA256 {
                    problems.append("untouched but original and master hashes differ: \(path)")
                }
            }
        }
        problems += report.missingMasters.map { "missing master: \($0)" }
        problems += report.sizeMismatches.map { "size differs: \($0)" }
        problems += report.unreadableSidecars.map { "unreadable sidecar: \($0)" }
        problems += report.orphanFiles.map { "not in any sidecar: \($0)" }

        let summary = "\(report.sidecars.count) items, \(matched) masters match."
        return problems.isEmpty
            ? "Match. \(summary)"
            : "MISMATCH. \(summary)\n" + problems.joined(separator: "\n")
    }

    static func removeDebugImports(database: GalleryDatabase, vault: VaultWriter) async throws -> String {
        let debug = try database.items().filter { record in
            let renditions = record.sidecar.renditions
            return !renditions.isEmpty && renditions.allSatisfy { $0.level == .untouched }
        }
        var removed = 0
        var kept: [String] = []
        for record in debug {
            try Task.checkCancellation()
            do {
                try vault.remove(itemID: record.sidecar.itemID)
                removed += 1
            } catch VaultWriterError.onlyCopy {
                kept.append(record.sidecarRelativePath)
            }
        }
        let left = try database.items().count
        var lines = ["Removed \(removed) untouched items. \(left) items left in the vault."]
        if !kept.isEmpty {
            lines.append("Kept \(kept.count) whose original is no longer in Photos (the only copy):")
            lines += kept
        }
        return lines.joined(separator: "\n")
    }

    private static func describe(_ sidecar: Sidecar) -> [String] {
        guard let rendition = sidecar.renditions.first(where: { $0.role == .original }) else {
            return ["Imported \(sidecar.originalFilename)."]
        }
        let size = ByteCountFormatter.string(fromByteCount: rendition.masterSize, countStyle: .file)
        return [
            "Imported \(sidecar.originalFilename) (\(size), \(rendition.codec), "
                + "\(rendition.pixelWidth)×\(rendition.pixelHeight), \(rendition.frameCount) frames)",
            "as \(rendition.masterFilename)",
            "SHA-256 \(rendition.masterSHA256)",
        ]
    }
}

/// The phone is nearly full, so the smallest video is the one most likely to fit.
struct SmallestConvertible {
    var asset: PHAsset?
    var size: Int64 = 0
    var notOnDevice = 0
    var special = 0
    var unreadable = 0

    var skippedSummary: String? {
        guard notOnDevice + special + unreadable > 0 else { return nil }
        return "Skipped smaller ones: \(notOnDevice) only in iCloud, \(special) staying in Photos, "
            + "\(unreadable) unreadable."
    }

    static func find(in videos: [PHAsset], excluding: Set<String> = []) async throws -> SmallestConvertible {
        let candidates = videos
            .filter { !excluding.contains($0.localIdentifier) }
            .compactMap { asset -> (asset: PHAsset, size: Int64)? in
                guard let resource = OriginalReader.resource(for: asset, role: .original),
                      let size = OriginalReader.fileSize(of: resource) else { return nil }
                return (asset, size)
            }
            .sorted { $0.size < $1.size }

        var pick = SmallestConvertible()
        for candidate in candidates {
            try Task.checkCancellation()
            let inventory: (subtypes: Set<String>, tracks: TrackInventory)
            do {
                inventory = try await OriginalReader.inventory(of: candidate.asset)
            } catch OriginalReadError.notOnDevice {
                pick.notOnDevice += 1
                continue
            } catch {
                pick.unreadable += 1
                continue
            }
            guard ConvertibilityRule.evaluate(subtypes: inventory.subtypes, tracks: inventory.tracks)
                    == .convertible else {
                pick.special += 1
                continue
            }
            pick.asset = candidate.asset
            pick.size = candidate.size
            return pick
        }
        return pick
    }
}
