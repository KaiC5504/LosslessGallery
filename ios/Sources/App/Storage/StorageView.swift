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
            // Normally done at launch; this covers a launch scan that failed or never ran.
            if health.lastCheck == nil, health.activity == nil {
                await health.scan()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                diskRefresh += 1
            }
        }
        .confirmationDialog("Rebuild the index?", isPresented: $confirmingRebuild, titleVisibility: .visible,
                            presenting: rebuildPlan) { _ in
            Button("Rebuild index", role: .destructive) {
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
                let summary = StorageSummary.compute(sidecars: sidecars,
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
                LabeledContent("Waiting in Recently Deleted",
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
                 + "Recently Deleted is emptied.")
        }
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
                Task { await health.checkEveryMaster() }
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
                 + "Rebuild index makes the library list again from the sidecar files. Neither changes a "
                 + "file in the vault.")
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
            let kept = check.keptFromIndex > 0
                ? " \(Self.count(check.keptFromIndex, "item", "items")) kept from the old index." : ""
            return "Index rebuilt from \(Self.count(check.itemCount, "sidecar", "sidecars")) on \(when)." + kept
        }
    }

    private static func rebuildMessage(_ plan: RebuildPlan) -> String {
        var lines = ["The library list is made again from the \(count(plan.sidecarCount, "sidecar file", "sidecar files")) "
                     + "in the vault."]
        if !plan.indexReadable {
            lines.append("The old index could not be read, so only items with a readable sidecar will be listed.")
        } else if plan.keptFromIndex > 0 {
            lines.append("\(count(plan.keptFromIndex, "item has", "items have")) no readable sidecar and will be "
                         + "kept from the old index as they are.")
        }
        lines.append("No file in the vault is changed.")
        return lines.joined(separator: " ")
    }

    private func planRebuild() {
        Task {
            do {
                rebuildPlan = try await health.planRebuild()
                confirmingRebuild = true
            } catch {
                rebuildError = error.localizedDescription
            }
        }
    }

    private func rebuild() {
        Task {
            do {
                try await health.rebuildIndex()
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
