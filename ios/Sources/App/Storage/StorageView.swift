import SwiftUI
import GalleryCore
import GalleryStore

struct StorageView: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        StorageDashboard(health: environment.vaultHealth)
    }
}

private struct StorageDashboard: View {
    private static let bannerLimit = 5

    @EnvironmentObject private var environment: AppEnvironment
    @ObservedObject var health: VaultHealth
    @AppStorage(AppSettings.Keys.pendingReclaimBytes) private var pendingReclaimBytes = 0
    @Environment(\.scenePhase) private var scenePhase
    @State private var sidecars: [Sidecar]?
    @State private var indexFailed = false
    @State private var disk: DiskFigures?
    @State private var diskRefresh = 0
    @State private var confirmingRebuild = false
    @State private var rebuildPlan: RebuildPlan?
    @State private var rebuildError: String?

    var body: some View {
        List {
            if !health.problems.isEmpty {
                problemsSection
            }
            if pendingReclaimBytes > 0 {
                Section {
                    ReclaimReminderView()
                }
            }
            summarySection
            recentlyDeletedSection
            Section("This iPhone") {
                LabeledContent("Free space", value: disk.map { Self.bytes($0.freeBytes) } ?? "…")
                LabeledContent("Vault folder on disk", value: disk.map { Self.bytes($0.vaultBytes) } ?? "…")
            }
            Section {
                NavigationLink {
                    DeleteOriginalsView()
                } label: {
                    Label("Delete originals", systemImage: "trash")
                }
            } footer: {
                Text("Lists the originals that are safe to remove from Photos.")
            }
            healthSection
        }
        .navigationTitle("Storage")
        .refreshable {
            await measureDisk()
        }
        .task {
            await observeIndex()
        }
        .task(id: diskRefresh) {
            await measureDisk()
        }
        .task {
            // Normally done at launch; this covers a launch scan that failed or never ran. It holds
            // the writer's lock, so it cannot catch the launch purge half done.
            if health.lastCheck == nil, health.activity == nil {
                await health.scan(through: environment.vault)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                diskRefresh += 1
            }
        }
        .confirmationDialog("Rebuild the index?", isPresented: $confirmingRebuild, titleVisibility: .visible,
                            presenting: rebuildPlan) { _ in
            Button("Rebuild index") {
                rebuild()
            }
        } message: { plan in
            Text(Self.rebuildMessage(plan))
        }
        .alert("The index was not rebuilt", isPresented: showingRebuildError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(rebuildError ?? "")
        }
    }

    private var problemsSection: some View {
        Section {
            Label(problemsTitle, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            ForEach(Array(health.problems.prefix(Self.bannerLimit).enumerated()), id: \.offset) { _, problem in
                Text(problem)
                    .font(.footnote)
            }
            if health.problems.count > Self.bannerLimit {
                NavigationLink("Show all \(health.problems.count)") {
                    ProblemListView(problems: health.problems)
                }
            }
        } footer: {
            Text("Nothing was changed or deleted. If you have a copy of the Vault folder, put the named "
                 + "files back, then tap Check vault.")
        }
    }

    private var problemsTitle: String {
        let count = health.problems.count
        return count == 1 ? "1 problem in the vault" : "\(count) problems in the vault"
    }

    private var summarySection: some View {
        Section {
            if let sidecars {
                // Trashed videos are counted under Recently Deleted instead.
                let summary = StorageSummary.compute(sidecars: sidecars.filter { $0.trashedAt == nil },
                                                     pendingReclaimBytes: Int64(max(0, pendingReclaimBytes)))
                if summary.convertedCount == 0 {
                    Text("Nothing converted yet.")
                        .foregroundStyle(.secondary)
                } else {
                    LabeledContent("Videos in the vault", value: summary.convertedCount.formatted())
                    LabeledContent("Original size", value: Self.bytes(summary.originalBytes))
                    LabeledContent("Current size", value: Self.bytes(summary.currentBytes))
                    LabeledContent("Saved", value: Self.saved(summary))
                }
                LabeledContent("Waiting in Photos' Recently Deleted",
                               value: summary.pendingReclaimBytes > 0 ? Self.bytes(summary.pendingReclaimBytes) : "None")
            } else if !indexFailed {
                ProgressView()
            }
            if indexFailed {
                Text("The library index could not be read, so these figures are not up to date.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Space")
        } footer: {
            Text("Space is freed on this iPhone only once an original has been deleted from Photos and "
                 + "Photos' Recently Deleted is emptied.")
        }
    }

    private var recentlyDeletedSection: some View {
        Section {
            NavigationLink {
                RecentlyDeletedView()
            } label: {
                LabeledContent {
                    Text(trashedText)
                } label: {
                    Label("Recently Deleted", systemImage: "trash")
                }
            }
            if let problem = environment.purgeProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } footer: {
            Text("Videos you delete in Lossless Gallery wait in Recently Deleted for \(TrashPolicy.keepDays) days "
                 + "and still take up space in the vault. After that they are removed for good the next time the "
                 + "app opens.")
        }
    }

    private var trashedText: String {
        guard let sidecars else { return "…" }
        var count = 0
        var bytes: Int64 = 0
        for sidecar in sidecars where sidecar.trashedAt != nil {
            count += 1
            for rendition in sidecar.renditions {
                bytes += rendition.masterSize
            }
        }
        guard count > 0 else { return "None" }
        return "\(Self.count(count, "video", "videos")), \(Self.bytes(bytes))"
    }

    private var healthSection: some View {
        Section {
            if let activity = health.activity {
                VStack(alignment: .leading, spacing: 8) {
                    Text(activity.title)
                    if let fraction = activity.fraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView()
                    }
                }
            } else if let lastCheck = health.lastCheck {
                Text(describe(lastCheck))
                    .foregroundStyle(.secondary)
            }
            Button("Check vault") {
                Task { await health.checkEveryMaster(through: environment.vault) }
            }
            .disabled(health.activity != nil)
            Button("Rebuild index") {
                planRebuild()
            }
            .disabled(health.activity != nil)
        } header: {
            Text("Vault health")
        } footer: {
            Text("Check vault reads every file and compares it with the checksum saved when it was stored. "
                 + "Rebuild index refreshes the library list from the sidecar files and removes nothing. "
                 + "Neither changes a file in the vault.")
        }
    }

    private var showingRebuildError: Binding<Bool> {
        Binding(
            get: { rebuildError != nil },
            set: { shown in
                if !shown { rebuildError = nil }
            })
    }

    private func describe(_ check: VaultCheckOutcome) -> String {
        let when = check.finishedAt.formatted(date: .abbreviated, time: .shortened)
        let clean = health.problems.isEmpty
        switch check.kind {
        case .scan:
            return "Scanned \(Self.count(check.itemCount, "item", "items")) on \(when)."
                + (clean ? " No problems found." : "")
        case .fullCheck:
            return "Checked \(Self.count(check.fileCount, "file", "files")) on \(when)."
                + (clean ? " Every file matches." : "")
        case .rebuild:
            return "Index refreshed from \(Self.count(check.itemCount, "sidecar", "sidecars")) on \(when)."
        }
    }

    private static func rebuildMessage(_ plan: RebuildPlan) -> String {
        let source = plan.sidecarCount == 1 ? "its sidecar file" : "their sidecar files"
        return "\(count(plan.sidecarCount, "item", "items")) will be refreshed from \(source) in the vault. "
            + "Nothing is removed from the library, and no file in the vault is changed."
    }

    private func planRebuild() {
        Task {
            // Nil means busy, or a scan failure that is now in the problems banner.
            guard let plan = await health.planRebuild(through: environment.vault) else { return }
            rebuildPlan = plan
            confirmingRebuild = true
        }
    }

    private func rebuild() {
        Task {
            do {
                try await health.rebuildIndex(through: environment.vault)
            } catch {
                rebuildError = error.localizedDescription
            }
        }
    }

    private func observeIndex() async {
        indexFailed = false
        var first = true
        for await records in environment.database.observeItems() {
            sidecars = records.map(\.sidecar)
            // The first value only repeats what `.task(id:)` measures on appearing.
            if !first {
                diskRefresh += 1
            }
            first = false
        }
        if !Task.isCancelled {
            indexFailed = true
        }
    }

    private func measureDisk() async {
        let vault = environment.layout.root
        let figures = await Task.detached(priority: .utility) {
            DiskFigures.measure(vault: vault)
        }.value
        // A newer measurement has been started in the meantime.
        if !Task.isCancelled {
            disk = figures
        }
    }

    private static func bytes(_ count: Int64?) -> String {
        guard let count else { return "Unknown" }
        return ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private static func saved(_ summary: StorageSummary) -> String {
        let percent = summary.savedFraction.formatted(.percent.precision(.fractionLength(0)))
        return "\(bytes(summary.savedBytes)) (\(percent))"
    }

    private static func count(_ value: Int, _ one: String, _ many: String) -> String {
        "\(value.formatted()) \(value == 1 ? one : many)"
    }
}

private struct ProblemListView: View {
    let problems: [String]

    var body: some View {
        List {
            ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
                Text(problem)
                    .font(.footnote)
                    .textSelection(.enabled)
            }
        }
        .navigationTitle("Vault problems")
    }
}

private struct DiskFigures: Sendable {
    var freeBytes: Int64?
    var vaultBytes: Int64?

    static func measure(vault: URL) -> DiskFigures {
        DiskFigures(freeBytes: freeSpace(at: vault), vaultBytes: allocatedSize(of: vault))
    }

    private static func freeSpace(at url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    /// What the files take up on disk, which is a little more than their sizes add up to.
    private static func allocatedSize(of folder: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: folder,
                                                              includingPropertiesForKeys: Array(keys)) else {
            return nil
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else {
                continue
            }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
