import AVFoundation
import SwiftUI
import Photos
import GalleryCore
import GalleryStore

/// Device-test actions, present in every Phase 1 build.
struct DeveloperView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var running: String?
    @State private var result: String?
    @State private var confirmingDeleteIndex = false

    var body: some View {
        List {
            Section {
                NavigationLink("Round-trip smallest video") {
                    RoundTripView()
                }
                NavigationLink("Round-trip + verify") {
                    RoundTripView(verifyingWith: "balanced")
                }
                NavigationLink("Round-trip + verify (bad quality)") {
                    RoundTripView(verifyingWith: RoundTripView.badQualityPreset)
                }
            }
            Section {
                Button("Convert smallest video on this phone") {
                    let videos = environment.photos.videos
                    let staging = environment.staging
                    let finisher = environment.finisher
                    run("Converting on this iPhone…") {
                        try await DeveloperActions.convertSmallestOnPhone(of: videos, staging: staging,
                                                                         finisher: finisher)
                    }
                }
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
                Button("Delete index", role: .destructive) {
                    confirmingDeleteIndex = true
                }
            }
            .disabled(running != nil)
            .confirmationDialog("Delete the library index?", isPresented: $confirmingDeleteIndex,
                                titleVisibility: .visible) {
                Button("Delete index", role: .destructive) {
                    let vault = environment.vault
                    run("Deleting the index…") {
                        try await DeveloperActions.deleteIndex(vault: vault)
                    }
                }
            } message: {
                Text("Every item leaves the library until Storage → Rebuild index reads the sidecars again. "
                     + "An item whose sidecar is missing or cannot be read does not come back, and what "
                     + "only the index held about it is lost. No file in the vault is touched, and the job "
                     + "queue stays.")
            }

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

    /// The phone route without the queue: hash, convert, verify and commit the smallest video.
    static func convertSmallestOnPhone(of videos: [PHAsset], staging: URL,
                                       finisher: ConversionFinisher) async throws -> String {
        let pick = try await SmallestConvertible.find(in: videos)
        guard let asset = pick.asset else {
            return "Nothing converted: no convertible video on this iPhone. \(pick.notOnDevice) only in iCloud, "
                + "\(pick.special) staying in Photos, \(pick.unreadable) unreadable."
        }
        guard let resource = OriginalReader.resource(for: asset, role: .original) else {
            throw OriginalReadError.noResource
        }
        let fileManager = FileManager.default
        // Under jobs/, so a folder left by a crash is swept up with the queue's own at next launch.
        let folder = staging.appendingPathComponent("jobs/\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: folder) }

        let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values.volumeAvailableCapacityForImportantUsage,
           !SpaceCheck.canFit(resultBytes: pick.size, freeBytes: free, reserve: VaultWriter.freeSpaceReserve) {
            throw JobRunnerError.notEnoughSpace(needed: pick.size + VaultWriter.freeSpaceReserve)
        }

        var hasher = SHA256Stream()
        var originalSize: Int64 = 0
        for try await piece in OriginalReader.chunks(of: resource) {
            try Task.checkCancellation()
            hasher.update(piece)
            originalSize += Int64(piece.count)
        }
        guard originalSize == pick.size else {
            throw JobRunnerError.sizeChanged(expected: pick.size, read: originalSize)
        }
        let originalSHA256 = hasher.finalizeHex()

        let original = try await OriginalReader.avAsset(for: asset, role: .original)
        let originalDolbyVision = await HEVCConverter.carriesDolbyVision(original)
        let staged = folder.appendingPathComponent("result.mov")
        let started = Date()
        let made = try await HEVCConverter().convert(asset: original, to: staged) { _ in }
        let seconds = Int(Date().timeIntervalSince(started).rounded())
        let resultSize = (try? fileManager.attributesOfItem(atPath: staged.path)[.size] as? NSNumber)?
            .int64Value ?? 0
        // finish consumes the staged file, so its Dolby Vision is read first.
        let resultDolbyVision = await HEVCConverter.carriesDolbyVision(AVURLAsset(url: staged))

        let outcome = try await finisher.finish(stagedFile: staged, asset: asset, role: .original, codec: "hevc",
                                                encoder: HEVCConverter.encoderName,
                                                originalSHA256: originalSHA256, originalSize: originalSize,
                                                helper: nil, policy: AppSettings.verificationPolicy)
        var lines = [
            "\(resource.originalFilename): \(format(originalSize)) → \(format(resultSize)) in \(seconds) s",
            "\(made.encoder), \(made.frames) frames written",
            "Dolby Vision: original \(originalDolbyVision ? "yes" : "no"), result \(resultDolbyVision ? "yes" : "no")",
        ]
        switch outcome {
        case .committed(let sidecar):
            lines.append("Passed. In the vault as Converted (hevc); the original is still in Photos.")
            if let record = sidecar.renditions.first(where: { $0.role == .original })?.verification {
                lines.append(ssimLine(record))
            }
        case .rejected(let record):
            lines.append("Rejected: \(record.failureReason ?? "no reason given"). Nothing was added to the vault.")
            lines.append(ssimLine(record))
        }
        if let skipped = pick.skippedSummary {
            lines.append(skipped)
        }
        return lines.joined(separator: "\n")
    }

    /// Empties the index, which is what "Rebuild index" has to recover from. The SQLite file
    /// itself stays: `GalleryDatabase` has no way to close it while the app runs.
    static func deleteIndex(vault: VaultWriter) async throws -> String {
        let count = try vault.emptyIndex()
        return "Index emptied: \(count) items removed from it. No vault file was touched. "
            + "Storage → Rebuild index brings back every item whose sidecar can be read."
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
        var converted: [String] = []
        for record in debug {
            try Task.checkCancellation()
            do {
                try vault.remove(itemID: record.sidecar.itemID)
                removed += 1
            } catch VaultWriterError.onlyCopy {
                kept.append(record.sidecarRelativePath)
            } catch VaultWriterError.notUntouched {
                converted.append(record.sidecarRelativePath)
            }
        }
        let left = try database.items().count
        var lines = ["Removed \(removed) untouched items. \(left) items left in the vault."]
        if !kept.isEmpty {
            lines.append("Kept \(kept.count) whose original is no longer in Photos (the only copy):")
            lines += kept
        }
        if !converted.isEmpty {
            lines.append("Kept \(converted.count) that gained a converted version since the list was read:")
            lines += converted
        }
        return lines.joined(separator: "\n")
    }

    private static func ssimLine(_ record: VerificationRecord) -> String {
        String(format: "SSIM mean %.4f (needs %.3f), worst %.4f (needs %.3f)", record.ssimMean,
               record.ssimMeanThreshold, record.ssimWorst, record.ssimWorstThreshold)
    }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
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
