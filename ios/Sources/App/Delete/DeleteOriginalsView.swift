import Combine
import Foundation
import Photos
import SwiftUI
import UIKit
import GalleryCore
import GalleryStore

/// The only place in the app that deletes originals from Photos. The list is a preview: when
/// the owner asks to delete, every selected item is checked again from live state (the index,
/// each master and each original in Photos read in full against its hash), and only what still
/// passes goes to Photos, which asks the owner to confirm. Vault masters are only ever read here.
struct DeleteOriginalsView: View {
    @EnvironmentObject private var environment: AppEnvironment

    init() {}

    var body: some View {
        DeleteOriginalsScreen(environment: environment, photos: environment.photos)
            .navigationTitle("Delete Originals")
    }
}

private struct DeleteOriginalsScreen: View {
    let environment: AppEnvironment
    @ObservedObject var photos: PhotoLibrary

    @StateObject private var model = DeleteOriginalsModel()
    @State private var showBlocked = false
    @State private var compareTarget: DeletionCompareTarget?
    @State private var backupWarning: BackupWarning?

    var body: some View {
        Group {
            if photos.status == .authorized {
                list
            } else {
                PhotosAccessView(photos: photos)
            }
        }
        .task {
            model.start(environment: environment)
        }
        .onDisappear {
            // Photos' dialog must not pop up over a screen the owner has already left.
            model.cancelCheck()
        }
        .fullScreenCover(item: $compareTarget) { target in
            CompareView(asset: target.asset, rendition: target.rendition, master: target.master)
        }
    }

    private var list: some View {
        List {
            Section {
                ReclaimReminderView()
            }
            if let outcome = model.outcome {
                Section("Last deletion") {
                    DeletionOutcomeRows(outcome: outcome)
                }
            }
            progressSection
            readySection
            blockedSection
        }
        .safeAreaInset(edge: .bottom) {
            deleteBar
        }
        .alert(backupWarningTitle, isPresented: showsBackupWarning, presenting: backupWarning) { warning in
            Button("Delete Anyway", role: .destructive) {
                model.deleteSelected(warning.ids)
            }
            Button("Cancel", role: .cancel) {}
        } message: { warning in
            Text(warning.withoutBackup == 1
                 ? "Once Recently Deleted in Photos is emptied, its original is gone and only the converted "
                    + "copy in Lossless Gallery remains."
                 : "Once Recently Deleted in Photos is emptied, their originals are gone and only the converted "
                    + "copies in Lossless Gallery remain.")
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !model.eligible.isEmpty {
                    Button(model.allSelected ? "Deselect All" : "Select All") {
                        if model.allSelected {
                            model.deselectAll()
                        } else {
                            model.selectAll()
                        }
                    }
                    .disabled(model.isRunning)
                }
            }
        }
    }

    @ViewBuilder
    private var progressSection: some View {
        switch model.phase {
        case .idle:
            EmptyView()
        case .checking(let done, let total):
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Reading the converted files and the originals")
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                    Text("\(DeleteFormat.bytes(done)) of \(DeleteFormat.bytes(total))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Button("Cancel") {
                    model.cancelCheck()
                }
            }
        case .deleting:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Waiting for Photos…")
                }
            }
        case .recording:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Noting the deletion in the vault…")
                }
            }
        }
    }

    @ViewBuilder
    private var readySection: some View {
        if !model.loaded {
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Looking for converted videos…")
                }
            }
        } else if let error = model.loadError {
            Section {
                Text(error)
            }
        } else if model.eligible.isEmpty {
            Section {
                Text(model.blocked.isEmpty
                     ? "Nothing to delete. A converted video whose original is still in Photos shows up here."
                     : "No converted video is ready yet. The ones below say why.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Section {
                ForEach(model.eligible) { candidate in
                    DeletionCandidateRow(candidate: candidate, thumbnails: environment.thumbnails,
                                         isSelected: model.selection.contains(candidate.id),
                                         onToggle: { model.toggle(candidate.id) },
                                         onCompare: compareAction(for: candidate))
                }
            } header: {
                Text("Ready to delete")
            } footer: {
                Text("Before Photos asks you to confirm, each selected video is checked again: its original "
                     + "in Photos and every converted file are read in full against their SHA-256.")
            }
            .disabled(model.isRunning)
        }
    }

    @ViewBuilder
    private var blockedSection: some View {
        if model.loaded, !model.blocked.isEmpty {
            Section {
                DisclosureGroup(isExpanded: $showBlocked) {
                    ForEach(model.blocked) { candidate in
                        DeletionCandidateRow(candidate: candidate, thumbnails: environment.thumbnails,
                                             isSelected: nil, onToggle: {},
                                             onCompare: compareAction(for: candidate))
                    }
                } label: {
                    Text("Not ready (\(model.blocked.count))")
                }
            }
            .disabled(model.isRunning)
        }
    }

    @ViewBuilder
    private var deleteBar: some View {
        if !model.eligible.isEmpty {
            Button(role: .destructive) {
                // The ids counted here are the ones deleted, whatever the selection does meanwhile.
                let ids = model.selectedIDs
                let count = model.countWithoutBackup(ids)
                if count > 0 {
                    backupWarning = BackupWarning(ids: ids, withoutBackup: count)
                } else {
                    model.deleteSelected(ids)
                }
            } label: {
                Text(deleteTitle)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.selectedIDs.isEmpty || model.isRunning)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private var deleteTitle: String {
        let count = model.selectedIDs.count
        switch count {
        case 0: return "Delete originals"
        case 1: return "Delete 1 original"
        default: return "Delete \(count) originals"
        }
    }

    private var showsBackupWarning: Binding<Bool> {
        Binding(get: { backupWarning != nil }, set: { if !$0 { backupWarning = nil } })
    }

    private var backupWarningTitle: String {
        let count = backupWarning?.withoutBackup ?? 0
        let selected = backupWarning?.ids.count ?? 0
        if count == selected {
            return count == 1 ? "This video has no backup on a PC" : "None of these \(count) videos has a backup on a PC"
        }
        return count == 1
            ? "1 of the \(selected) selected videos has no backup on a PC"
            : "\(count) of the \(selected) selected videos have no backup on a PC"
    }

    private func compareAction(for candidate: DeletionCandidate) -> (() -> Void)? {
        guard let target = candidate.compare else { return nil }
        return { compareTarget = target }
    }
}

@MainActor
private final class DeleteOriginalsModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking(done: Int64, total: Int64)
        case deleting
        case recording
    }

    private struct Dependencies {
        let database: GalleryDatabase
        let layout: VaultLayout
        let vault: VaultWriter
        let photos: PhotoLibrary
    }

    private static let cancelledNotice = "Cancelled. Nothing was deleted."

    @Published private(set) var eligible: [DeletionCandidate] = []
    @Published private(set) var blocked: [DeletionCandidate] = []
    @Published private(set) var loaded = false
    @Published private(set) var loadError: String?
    @Published private(set) var selection: Set<UUID> = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var outcome: DeletionOutcome?

    private var dependencies: Dependencies?
    private var subscription: AnyCancellable?
    private var refreshTask: Task<Void, Never>?
    private var checkTask: Task<DeletionEvaluation, Error>?
    private var runID = UUID()
    private var cancelRequested = false

    var isRunning: Bool { phase != .idle }
    var selectedIDs: Set<UUID> { selection.intersection(eligible.map(\.id)) }
    var allSelected: Bool { !eligible.isEmpty && selectedIDs.count == eligible.count }
    func countWithoutBackup(_ ids: Set<UUID>) -> Int {
        eligible.filter { ids.contains($0.id) && DeletionChecks.backupPCName(of: $0.sidecar) == nil }.count
    }

    func start(environment: AppEnvironment) {
        if dependencies == nil {
            dependencies = Dependencies(database: environment.database, layout: environment.layout,
                                        vault: environment.vault, photos: environment.photos)
            // The library changes whenever Photos or the index does, edits made in Photos included.
            subscription = environment.library.$entries
                .dropFirst()
                .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.refresh()
                }
        }
        refresh()
    }

    func refresh() {
        guard let dependencies, !isRunning else { return }
        let database = dependencies.database
        let layout = dependencies.layout
        refreshTask?.cancel()
        refreshTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try DeletionChecks.candidates(database: database, layout: layout) }
            }.value
            guard !Task.isCancelled, !isRunning else { return }
            switch result {
            case .success(let candidates):
                eligible = candidates.filter { $0.eligibility == .eligible }
                blocked = candidates.filter { $0.eligibility != .eligible }
                selection.formIntersection(eligible.map(\.id))
                loadError = nil
            case .failure(let error):
                // A stale list would keep the Delete button live for items nobody re-read.
                eligible = []
                blocked = []
                selection = []
                loadError = "The vault index could not be read: \(error.localizedDescription)"
            }
            loaded = true
        }
    }

    func toggle(_ id: UUID) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    func selectAll() {
        selection = Set(eligible.map(\.id))
    }

    func deselectAll() {
        selection = []
    }

    /// `ids` are the items the owner confirmed; each is checked in full whatever the list shows now.
    func deleteSelected(_ ids: Set<UUID>) {
        guard let dependencies, !isRunning, !ids.isEmpty else { return }
        let database = dependencies.database
        let layout = dependencies.layout
        let vault = dependencies.vault
        let photos = dependencies.photos
        let run = UUID()
        runID = run
        cancelRequested = false
        outcome = nil
        refreshTask?.cancel()
        phase = .checking(done: 0, total: 0)

        let progress: @Sendable (Int64, Int64) -> Void = { [weak self] done, total in
            Task { @MainActor in
                self?.report(done: done, total: total, run: run)
            }
        }
        let names = Dictionary((eligible + blocked).map { ($0.id, $0.sidecar.originalFilename) },
                               uniquingKeysWith: { first, _ in first })
        let check = Task.detached(priority: .userInitiated) { () async throws -> DeletionEvaluation in
            let checked = try await DeletionChecks.checkFiles(of: ids, database: database, layout: layout,
                                                              progress: progress)
            try Task.checkCancellation()
            let found = Set(checked.map(\.record.sidecar.itemID))
            let missing = ids.subtracting(found).map { names[$0] ?? $0.uuidString }.sorted()
            return try DeletionChecks.evaluate(checked, missing: missing, database: database, layout: layout)
        }
        checkTask = check
        Task {
            await finish(check, database: database, layout: layout, vault: vault, photos: photos)
        }
    }

    /// Only while files are being hashed and albums noted: once Photos has been asked, its own
    /// dialog is the owner's way out.
    func cancelCheck() {
        guard case .checking = phase else { return }
        cancelRequested = true
        checkTask?.cancel()
    }

    private func report(done: Int64, total: Int64, run: UUID) {
        guard run == runID, case .checking(let shown, _) = phase else { return }
        phase = .checking(done: max(shown, min(done, total)), total: total)
    }

    private func finish(_ check: Task<DeletionEvaluation, Error>, database: GalleryDatabase, layout: VaultLayout,
                        vault: VaultWriter, photos: PhotoLibrary) async {
        let evaluation: DeletionEvaluation
        do {
            evaluation = try await check.value
        } catch is CancellationError {
            end(DeletionOutcome(notice: Self.cancelledNotice))
            return
        } catch {
            end(DeletionOutcome(notice: "The check could not finish, so nothing was deleted: "
                                + DeleteFormat.sentence(error.localizedDescription)))
            return
        }
        // The check may have finished in the moment between the tap and the task noticing.
        if cancelRequested {
            end(DeletionOutcome(notice: Self.cancelledNotice))
            return
        }
        guard !evaluation.survivors.isEmpty else {
            end(DeletionOutcome(notice: "Nothing passed the check, so nothing was deleted.", kept: evaluation.kept))
            return
        }

        // Photos forgets which albums an original was in once it is deleted, so they are copied
        // into the vault first. An item whose albums could not be noted stays in Photos.
        let checked = evaluation.survivors
        let albumFailures = await Task.detached(priority: .userInitiated) {
            DeletionChecks.refreshAlbums(of: checked, photos: photos, vault: vault)
        }.value
        if cancelRequested {
            end(DeletionOutcome(notice: Self.cancelledNotice))
            return
        }
        let noted = evaluation.survivors.filter { albumFailures[$0.record.sidecar.itemID] == nil }
        var kept = evaluation.kept + evaluation.survivors.compactMap { survivor -> DeletionKeptItem? in
            guard let message = albumFailures[survivor.record.sidecar.itemID] else { return nil }
            return DeletionKeptItem(name: survivor.record.sidecar.originalFilename,
                                    reason: "its albums could not be noted in the vault: "
                                        + DeleteFormat.sentence(message))
        }
        guard !noted.isEmpty else {
            end(DeletionOutcome(notice: "Albums could not be noted in the vault for what passed the check, so nothing was deleted.",
                                kept: kept))
            return
        }

        // Noting the albums wrote each item again, so the vault is read once more right before
        // Photos is asked: an item trashed or changed since the check keeps its original.
        let recheck = await Task.detached(priority: .userInitiated) {
            Result { try DeletionChecks.recheck(noted, database: database, layout: layout) }
        }.value
        let refused: [UUID: String]
        switch recheck {
        case .success(let reasons):
            refused = reasons
        case .failure(let error):
            end(DeletionOutcome(notice: "The check could not finish, so nothing was deleted: "
                                + DeleteFormat.sentence(error.localizedDescription), kept: kept))
            return
        }
        let survivors = noted.filter { refused[$0.record.sidecar.itemID] == nil }
        kept += noted.compactMap { survivor -> DeletionKeptItem? in
            guard let reason = refused[survivor.record.sidecar.itemID] else { return nil }
            return DeletionKeptItem(name: survivor.record.sidecar.originalFilename, reason: reason)
        }
        guard !survivors.isEmpty else {
            end(DeletionOutcome(notice: "Nothing passed the check, so nothing was deleted.", kept: kept))
            return
        }

        phase = .deleting
        do {
            try await DeletionChecks.deleteFromPhotos(survivors.map(\.asset))
        } catch {
            end(DeletionOutcome(notice: Self.notice(forFailed: error, survivors: survivors), kept: kept))
            return
        }

        // Counted before recording, so the total survives the app being killed mid-way: every
        // survivor is in Recently Deleted whether or not the vault manages to note it.
        let freed = survivors.reduce(Int64(0)) { $0 + DeletionChecks.photosBytes(of: $1.record.sidecar) }
        AppSettings.pendingReclaimBytes += freed

        phase = .recording
        let deletedAt = Date()
        let failures = await Task.detached(priority: .userInitiated) {
            DeletionChecks.recordDeleted(survivors, vault: vault, at: deletedAt)
        }.value
        end(DeletionOutcome(deleted: survivors.count, kept: kept, recordFailures: failures))
    }

    private func end(_ result: DeletionOutcome) {
        checkTask = nil
        phase = .idle
        outcome = result
        refresh()
    }

    /// Nothing is marked deleted after a failure. Photos applies a change as a whole, but if
    /// any original has gone all the same the owner should hear that the vault now holds the
    /// only copy.
    private static func notice(forFailed error: Error, survivors: [DeletionSurvivor]) -> String {
        var notice = DeletionChecks.isCancelledByOwner(error)
            ? "You cancelled in the Photos dialog. Nothing was deleted."
            : "Photos did not delete them, so nothing was marked deleted: "
                + DeleteFormat.sentence(error.localizedDescription)
        let stillInPhotos = DeletionChecks.fetchAssets(survivors.map(\.asset.localIdentifier))
        let gone = survivors.filter { stillInPhotos[$0.asset.localIdentifier] == nil }
        if !gone.isEmpty {
            let names = gone.map(\.record.sidecar.originalFilename).joined(separator: ", ")
            notice += " Even so, these are no longer in Photos: \(names). Their converted files in the vault "
                + "are now the only copies and were not touched."
        }
        return notice
    }
}

// PhotoKit model objects are immutable snapshots, so handing them between threads is safe.
private struct DeletionCandidate: Identifiable, @unchecked Sendable {
    let record: ItemRecord
    let asset: PHAsset
    let eligibility: Eligibility
    let compare: DeletionCompareTarget?

    var id: UUID { record.sidecar.itemID }
    var sidecar: Sidecar { record.sidecar }

    var blockedReason: String? {
        if case .blocked(let reason) = eligibility { return reason }
        return nil
    }
}

private struct DeletionSurvivor: @unchecked Sendable {
    let record: ItemRecord
    let asset: PHAsset
}

private struct DeletionCheckedItem: Sendable {
    let record: ItemRecord
    /// In the order of the sidecar's renditions; nil where the name would leave the folder.
    let masterURLs: [URL?]
    let hashMatches: [RenditionRole: Bool]
    /// Each role's resource in Photos, read in full and compared by SHA-256.
    let originals: [RenditionRole: PhotosResourceMatch]
}

private struct OriginalToRead {
    let role: RenditionRole
    let renditions: [Rendition]
    let resource: PHAssetResource?
    /// The size PhotoKit reports, when it does.
    let expected: Int64?

    /// What the read adds to the progress bar; a role with no resource is not read.
    var progressBytes: Int64 {
        guard resource != nil else { return 0 }
        return expected ?? renditions.first?.originalSize ?? 0
    }
}

private struct DeletionEvaluation: Sendable {
    let survivors: [DeletionSurvivor]
    let kept: [DeletionKeptItem]
}

private struct DeletionKeptItem: Identifiable, Sendable {
    let id = UUID()
    let name: String
    let reason: String
}

private struct DeletionRecordFailure: Identifiable, Sendable {
    let id = UUID()
    let name: String
    let message: String
}

private struct DeletionOutcome {
    var deleted = 0
    var notice: String?
    var kept: [DeletionKeptItem] = []
    var recordFailures: [DeletionRecordFailure] = []
}

private struct BackupWarning {
    let ids: Set<UUID>
    let withoutBackup: Int
}

private struct DeletionCompareTarget: Identifiable {
    let itemID: UUID
    let asset: PHAsset
    let rendition: Rendition
    let master: URL

    var id: UUID { itemID }
}

private enum DeleteOriginalsError: LocalizedError {
    case photosRefused

    var errorDescription: String? {
        switch self {
        case .photosRefused: return "Photos refused without giving a reason."
        }
    }
}

/// PhotoKit and file work. Listing, hashing and recording block, so they run off the main actor.
private enum DeletionChecks {
    private static let hashChunkSize = 4 << 20
    private static let progressStep: Int64 = 32 << 20

    /// An item needs at least one verified conversion to be offered: deleting the original of an
    /// untouched copy frees nothing, and a failed conversion is not a replacement.
    static func isConverted(_ sidecar: Sidecar) -> Bool {
        sidecar.renditions.contains { $0.level != .untouched && $0.verification?.passed == true }
    }

    /// What Photos holds for the item, and so what deleting it frees once Recently Deleted is emptied.
    static func photosBytes(of sidecar: Sidecar) -> Int64 {
        sidecar.renditions.reduce(0) { $0 + $1.originalSize }
    }

    static func vaultBytes(of sidecar: Sidecar) -> Int64 {
        sidecar.renditions.reduce(0) { $0 + $1.masterSize }
    }

    /// The PC holding the item's backup, or nil unless every rendition has one of its own original:
    /// deleting the asset removes the edit along with the original.
    static func backupPCName(of sidecar: Sidecar) -> String? {
        DeletionEligibility.backup(of: sidecar)?.pcText
    }

    /// Returns the error message for each item whose albums could not be written. An empty answer
    /// looks the same as a failed fetch and the titles cannot be read once the original is gone,
    /// so it leaves the stored titles alone.
    static func refreshAlbums(of survivors: [DeletionSurvivor], photos: PhotoLibrary,
                              vault: VaultWriter) -> [UUID: String] {
        var failures: [UUID: String] = [:]
        for survivor in survivors {
            let titles = photos.albumTitles(for: survivor.asset)
            guard !titles.isEmpty else { continue }
            let itemID = survivor.record.sidecar.itemID
            do {
                try vault.setAlbums(itemID: itemID, titles)
            } catch {
                failures[itemID] = error.localizedDescription
            }
        }
        return failures
    }

    /// Deleting the asset removes its original and its edit together. These checks apply on top
    /// of GalleryCore's rule and do not rely on it knowing them.
    static func appBlockReason(_ sidecar: Sidecar, asset: PHAsset, converting: Set<String>) -> String? {
        guard let original = sidecar.renditions.first(where: { $0.role == .original }) else {
            return "original has not been converted"
        }
        if converting.contains(asset.localIdentifier) {
            return "a conversion is in progress"
        }
        guard let resource = OriginalReader.resource(for: asset, role: .original),
              let size = OriginalReader.fileSize(of: resource), size == original.originalSize else {
            return "original does not match the converted file"
        }
        return nil
    }

    static func eligibility(of sidecar: Sidecar, asset: PHAsset?, facts: DeletionFacts,
                            converting: Set<String>) -> Eligibility {
        let rule = DeletionEligibility.evaluate(sidecar, facts: facts)
        guard rule == .eligible else { return rule }
        guard let asset else { return .blocked("original is no longer in Photos") }
        if let reason = appBlockReason(sidecar, asset: asset, converting: converting) {
            return .blocked(reason)
        }
        return .eligible
    }

    static func convertingIdentifiers(database: GalleryDatabase) throws -> Set<String> {
        let live = Set(JobState.allCases.filter { !$0.isTerminal })
        return Set(try database.jobs(in: live).map(\.photosLocalIdentifier))
    }

    /// Items whose original is no longer in Photos are left out: there is nothing to delete.
    static func candidates(database: GalleryDatabase, layout: VaultLayout) throws -> [DeletionCandidate] {
        let records = try database.items().filter { isConverted($0.sidecar) }
        let converting = try convertingIdentifiers(database: database)
        let assets = fetchAssets(records.compactMap(\.sidecar.photosLocalIdentifier))
        return records.compactMap { record -> DeletionCandidate? in
            guard let identifier = record.sidecar.photosLocalIdentifier,
                  let asset = assets[identifier] else { return nil }
            let playable = record.sidecar.playableRendition
            var playableMaster: URL?
            var exists: [RenditionRole: Bool] = [:]
            // Hashing every master here would take minutes, so a size check stands in until the
            // owner asks to delete, when every master is read in full.
            var sizeMatches: [RenditionRole: Bool] = [:]
            for rendition in record.sidecar.renditions {
                let url = masterURL(of: rendition, in: record, layout: layout)
                let size = url.flatMap(fileSize(at:))
                exists[rendition.role] = (exists[rendition.role] ?? true) && size != nil
                sizeMatches[rendition.role] = (sizeMatches[rendition.role] ?? true) && size == rendition.masterSize
                if rendition == playable, size != nil {
                    playableMaster = url
                }
            }
            let facts = DeletionFacts(stage: .listing, assetExists: true, assetHasEdit: hasEdit(asset),
                                      photosResources: resourcesBySize(of: record.sidecar, asset: asset),
                                      masterExists: exists, masterHashMatches: sizeMatches)
            var compare: DeletionCompareTarget?
            if let playable, let playableMaster {
                compare = DeletionCompareTarget(itemID: record.sidecar.itemID, asset: asset,
                                                rendition: playable, master: playableMaster)
            }
            return DeletionCandidate(record: record, asset: asset,
                                     eligibility: eligibility(of: record.sidecar, asset: asset, facts: facts,
                                                              converting: converting),
                                     compare: compare)
        }
    }

    /// Reads the index afresh, hashes every master of the chosen items, and then every Photos
    /// resource they were made from. A master that cannot be read counts as not matching, an
    /// original that cannot be read as unknown, which blocks.
    static func checkFiles(of itemIDs: Set<UUID>, database: GalleryDatabase, layout: VaultLayout,
                           progress: (Int64, Int64) -> Void) async throws -> [DeletionCheckedItem] {
        let records = try database.items().filter { itemIDs.contains($0.sidecar.itemID) }
        let urls = records.map { record in
            record.sidecar.renditions.map { masterURL(of: $0, in: record, layout: layout) }
        }
        let assets = fetchAssets(records.compactMap(\.sidecar.photosLocalIdentifier))
        let originals = records.map { record -> [OriginalToRead] in
            guard let asset = record.sidecar.photosLocalIdentifier.flatMap({ assets[$0] }) else { return [] }
            return roles(of: record.sidecar).map { role in
                let renditions = record.sidecar.renditions.filter { $0.role == role }
                let resource = OriginalReader.resource(for: asset, role: role)
                return OriginalToRead(role: role, renditions: renditions, resource: resource,
                                      expected: resource.flatMap(OriginalReader.fileSize(of:)))
            }
        }
        let masterBytes = urls.joined().reduce(Int64(0)) { sum, url in
            sum + (url.flatMap(fileSize(at:)) ?? 0)
        }
        let total = originals.joined().reduce(masterBytes) { $0 + $1.progressBytes }
        var done: Int64 = 0
        var reported: Int64 = 0
        progress(0, total)

        var masterMatches: [[RenditionRole: Bool]] = []
        for (record, masterURLs) in zip(records, urls) {
            var matches: [RenditionRole: Bool] = [:]
            for (rendition, url) in zip(record.sidecar.renditions, masterURLs) {
                var matched = false
                if let url, FileManager.default.fileExists(atPath: url.path) {
                    do {
                        let digest = try sha256(of: url) { count in
                            done += Int64(count)
                            if done - reported >= progressStep {
                                reported = done
                                progress(done, total)
                            }
                        }
                        matched = digest == rendition.masterSHA256
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        matched = false
                    }
                }
                matches[rendition.role] = (matches[rendition.role] ?? true) && matched
            }
            masterMatches.append(matches)
        }

        var checked: [DeletionCheckedItem] = []
        for ((record, masterURLs), (matches, toRead)) in zip(zip(records, urls), zip(masterMatches, originals)) {
            var found: [RenditionRole: PhotosResourceMatch] = [:]
            for original in toRead {
                // The resource it was made from has gone. GalleryCore ignores that for the edited
                // role once Photos reports no edit (a reverted edit) and blocks on it otherwise.
                guard let resource = original.resource else {
                    found[original.role] = .different
                    continue
                }
                do {
                    let read = try await originalSHA256(of: resource) { count in
                        done += Int64(count)
                        if done - reported >= progressStep {
                            reported = done
                            progress(done, total)
                        }
                    }
                    // A read that stops early without an error hashes differently, which would
                    // wrongly tell the owner the video changed.
                    if read.bytes == 0 || (original.expected.map { $0 != read.bytes } ?? false) {
                        found[original.role] = .unknown
                    } else {
                        found[original.role] = PhotosResourceMatch.content(sha256: read.sha256,
                                                                           renditions: original.renditions)
                    }
                } catch {
                    if error is CancellationError || Task.isCancelled {
                        throw CancellationError()
                    }
                    let onlyInICloud = (error as? OriginalReadError) == .notOnDevice
                    found[original.role] = onlyInICloud ? .onlyInICloud : .unknown
                }
            }
            checked.append(DeletionCheckedItem(record: record, masterURLs: masterURLs, hashMatches: matches,
                                               originals: found))
        }
        progress(done, total)
        return checked
    }

    static func roles(of sidecar: Sidecar) -> [RenditionRole] {
        var seen: Set<RenditionRole> = []
        return sidecar.renditions.map(\.role).filter { seen.insert($0).inserted }
    }

    /// The list's stand-in for reading every original: a size that differs from the one converted
    /// proves a change, and the same size waits for the full read before deleting.
    static func resourcesBySize(of sidecar: Sidecar, asset: PHAsset) -> [RenditionRole: PhotosResourceMatch] {
        var found: [RenditionRole: PhotosResourceMatch] = [:]
        for role in roles(of: sidecar) {
            guard let resource = OriginalReader.resource(for: asset, role: role) else {
                found[role] = .different
                continue
            }
            found[role] = PhotosResourceMatch.size(OriginalReader.fileSize(of: resource),
                                                   renditions: sidecar.renditions.filter { $0.role == role })
        }
        return found
    }

    /// The last word before Photos is asked. The sidecar must be the one that was hashed, its file
    /// must say the same, and the asset is fetched again so an edit made during the check still
    /// blocks.
    static func evaluate(_ checked: [DeletionCheckedItem], missing: [String],
                         database: GalleryDatabase, layout: VaultLayout) throws -> DeletionEvaluation {
        let current = Dictionary(try database.items().map { ($0.sidecar.itemID, $0) },
                                 uniquingKeysWith: { first, _ in first })
        let converting = try convertingIdentifiers(database: database)
        let assets = fetchAssets(checked.compactMap(\.record.sidecar.photosLocalIdentifier))
        var survivors: [DeletionSurvivor] = []
        var kept = missing.map { DeletionKeptItem(name: $0, reason: "no longer in the vault index") }
        var claimed: Set<String> = []
        for item in checked {
            let sidecar = item.record.sidecar
            let name = sidecar.originalFilename
            guard current[sidecar.itemID] == item.record else {
                kept.append(DeletionKeptItem(name: name, reason: "changed in the vault while it was being checked"))
                continue
            }
            let file = sidecarFile(of: item.record, layout: layout)
            if case .blocked(let reason) = DeletionEligibility.agreement(indexed: sidecar, file: file) {
                kept.append(DeletionKeptItem(name: name, reason: reason))
                continue
            }
            guard isConverted(sidecar) else {
                kept.append(DeletionKeptItem(name: name, reason: "not converted"))
                continue
            }
            let asset = sidecar.photosLocalIdentifier.flatMap { assets[$0] }
            var exists: [RenditionRole: Bool] = [:]
            for (rendition, url) in zip(sidecar.renditions, item.masterURLs) {
                let found = url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                exists[rendition.role] = (exists[rendition.role] ?? true) && found
            }
            // The originals were read before this fetch, so a size that has moved since still blocks.
            var resources = item.originals
            if let asset {
                for (role, now) in resourcesBySize(of: sidecar, asset: asset) where now == .different {
                    resources[role] = .different
                }
            }
            let facts = DeletionFacts(stage: .beforeDelete, assetExists: asset != nil,
                                      assetHasEdit: asset.map(hasEdit) ?? false, photosResources: resources,
                                      masterExists: exists, masterHashMatches: item.hashMatches)
            switch eligibility(of: sidecar, asset: asset, facts: facts, converting: converting) {
            case .blocked(let reason):
                kept.append(DeletionKeptItem(name: name, reason: reason))
            case .eligible:
                guard let asset, claimed.insert(asset.localIdentifier).inserted else {
                    kept.append(DeletionKeptItem(name: name, reason: "another vault item has the same original"))
                    continue
                }
                survivors.append(DeletionSurvivor(record: item.record, asset: asset))
            }
        }
        return DeletionEvaluation(survivors: survivors, kept: kept)
    }

    /// Why each survivor whose row or sidecar file changed in a way that matters since `evaluate`
    /// must keep its original: trashed, gone from the index, its file disagreeing with its row, or
    /// other masters than the ones hashed.
    static func recheck(_ survivors: [DeletionSurvivor], database: GalleryDatabase,
                        layout: VaultLayout) throws -> [UUID: String] {
        let current = Dictionary(try database.items().map { ($0.sidecar.itemID, $0) },
                                 uniquingKeysWith: { first, _ in first })
        var refused: [UUID: String] = [:]
        for survivor in survivors {
            let itemID = survivor.record.sidecar.itemID
            guard let row = current[itemID] else {
                refused[itemID] = "no longer in the vault index"
                continue
            }
            let file = sidecarFile(of: row, layout: layout)
            if case .blocked(let reason) = DeletionEligibility.agreement(indexed: row.sidecar, file: file) {
                refused[itemID] = reason
            } else if row.sidecarRelativePath != survivor.record.sidecarRelativePath
                        || row.sidecar.renditions != survivor.record.sidecar.renditions {
                refused[itemID] = "changed in the vault while it was being checked"
            }
        }
        return refused
    }

    static func sidecarFile(of record: ItemRecord, layout: VaultLayout) -> SidecarFile {
        let url = layout.root.appendingPathComponent(record.sidecarRelativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url), let sidecar = try? SidecarCodec.decode(data) else {
            return .unreadable
        }
        return .found(sidecar)
    }

    /// One change request for all of them, so the owner sees a single system confirmation.
    static func deleteFromPhotos(_ assets: [PHAsset]) async throws {
        let targets = assets as NSArray
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.deleteAssets(targets)
            }, completionHandler: { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: error ?? DeleteOriginalsError.photosRefused)
                }
            })
        }
    }

    static func recordDeleted(_ survivors: [DeletionSurvivor], vault: VaultWriter,
                              at date: Date) -> [DeletionRecordFailure] {
        var failures: [DeletionRecordFailure] = []
        for survivor in survivors {
            do {
                try vault.markOriginalDeleted(itemID: survivor.record.sidecar.itemID, at: date)
            } catch {
                failures.append(DeletionRecordFailure(name: survivor.record.sidecar.originalFilename,
                                                      message: error.localizedDescription))
            }
        }
        return failures
    }

    /// The owner's "Don't Allow" has been reported as code 3072 in Photos' domain and in Cocoa's.
    static func isCancelledByOwner(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == PHPhotosError.errorDomain {
            return error.code == PHPhotosError.Code.userCancelled.rawValue
        }
        return error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError
    }

    static func fetchAssets(_ identifiers: [String]) -> [String: PHAsset] {
        guard !identifiers.isEmpty else { return [:] }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        let assets = result.objects(at: IndexSet(integersIn: 0..<result.count))
        return Dictionary(assets.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Any sign of an edit counts: a false "edited" only blocks, a missed one would lose the edit.
    static func hasEdit(_ asset: PHAsset) -> Bool {
        asset.hasAdjustments || PHAssetResource.assetResources(for: asset).contains {
            $0.type == .fullSizeVideo || $0.type == .adjustmentData
        }
    }

    private static func masterURL(of rendition: Rendition, in record: ItemRecord, layout: VaultLayout) -> URL? {
        layout.masterURL(named: rendition.masterFilename, besideSidecarAt: record.sidecarRelativePath)
    }

    private static func fileSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return (attributes[.size] as? NSNumber)?.int64Value
    }

    /// Streams the file so memory stays flat however large it is, and stops at cancellation.
    private static func sha256(of url: URL, onChunk: (Int) -> Void) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var stream = SHA256Stream()
        while true {
            try Task.checkCancellation()
            let count = try autoreleasepool { () throws -> Int in
                guard let chunk = try handle.read(upToCount: hashChunkSize), !chunk.isEmpty else { return 0 }
                stream.update(chunk)
                return chunk.count
            }
            guard count > 0 else { break }
            onChunk(count)
        }
        return stream.finalizeHex()
    }

    /// Through the same local-only reader the conversion used, so an original in iCloud fails
    /// instead of downloading.
    private static func originalSHA256(of resource: PHAssetResource,
                                       onChunk: (Int) -> Void) async throws -> (sha256: String, bytes: Int64) {
        var stream = SHA256Stream()
        var bytes: Int64 = 0
        for try await piece in OriginalReader.chunks(of: resource) {
            try Task.checkCancellation()
            stream.update(piece)
            bytes += Int64(piece.count)
            onChunk(piece.count)
        }
        try Task.checkCancellation()
        return (stream.finalizeHex(), bytes)
    }
}

private struct DeletionCandidateRow: View {
    let candidate: DeletionCandidate
    let thumbnails: ThumbnailProvider
    /// Nil for a blocked item, which cannot be selected.
    let isSelected: Bool?
    let onToggle: () -> Void
    let onCompare: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            if let isSelected {
                Button(action: onToggle) {
                    summary(isSelected: isSelected)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else {
                summary(isSelected: nil)
            }
            if let onCompare {
                Button("Compare", action: onCompare)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func summary(isSelected: Bool?) -> some View {
        HStack(spacing: 12) {
            if let isSelected {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
            }
            DeletionThumbnail(asset: candidate.asset, thumbnails: thumbnails)
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.sidecar.originalFilename)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(details)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if let pcName = DeletionChecks.backupPCName(of: candidate.sidecar) {
                    Text("Original backed up on \(pcName)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let reason = candidate.blockedReason {
                    Text(DeleteFormat.capitalized(reason))
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var details: String {
        let sidecar = candidate.sidecar
        let before = DeleteFormat.bytes(DeletionChecks.photosBytes(of: sidecar))
        let after = DeleteFormat.bytes(DeletionChecks.vaultBytes(of: sidecar))
        return "\(DeleteFormat.date(sidecar.captureDate)) · \(before) → \(after)"
    }
}

private struct DeletionThumbnail: View {
    private static let side: CGFloat = 56

    let asset: PHAsset
    let thumbnails: ThumbnailProvider
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color(uiColor: .secondarySystemBackground))
            .frame(width: Self.side, height: Self.side)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)
            .task(id: loadKey) {
                let pixels = Self.side * displayScale
                for await next in thumbnails.photoThumbnails(for: asset, pixelSize: CGSize(width: pixels, height: pixels)) {
                    image = next
                }
            }
    }

    /// An edit in Photos keeps the identifier but changes the picture.
    private var loadKey: String {
        "\(asset.localIdentifier)|\(asset.modificationDate?.timeIntervalSinceReferenceDate ?? 0)"
    }
}

private struct DeletionOutcomeRows: View {
    let outcome: DeletionOutcome

    var body: some View {
        if outcome.deleted > 0 {
            Text(deletedText)
        }
        if let notice = outcome.notice {
            Text(notice)
        }
        ForEach(outcome.recordFailures) { failure in
            Text("Photos deleted the original of \(failure.name), but noting that in the vault failed: "
                 + "\(DeleteFormat.sentence(failure.message)) Its converted file is now the only copy "
                 + "and was not touched.")
                .foregroundStyle(.red)
        }
        ForEach(outcome.kept) { item in
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                Text("Kept in Photos: \(item.reason)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var deletedText: String {
        outcome.deleted == 1
            ? "Deleted 1 original. It is in Recently Deleted in Photos and still plays here from the vault."
            : "Deleted \(outcome.deleted) originals. They are in Recently Deleted in Photos and still play "
                + "here from the vault."
    }
}

private enum DeleteFormat {
    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    static func date(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown date"
    }

    /// GalleryCore's reasons are lower case, written to sit inside a sentence.
    static func capitalized(_ reason: String) -> String {
        reason.prefix(1).uppercased() + reason.dropFirst()
    }

    static func sentence(_ text: String) -> String {
        guard let last = text.last, !".!?".contains(last) else { return text }
        return text + "."
    }
}
