import Photos
import SwiftUI
import UIKit
import GalleryCore
import GalleryStore

/// Trashed vault items. Removing one here can delete the only copy of a video, so every removal
/// is confirmed in words that say so; when the app cannot tell whether the original is still in
/// Photos, it says "only copy".
struct RecentlyDeletedView: View {
    @EnvironmentObject private var environment: AppEnvironment

    init() {}

    var body: some View {
        RecentlyDeletedScreen(environment: environment, photos: environment.photos,
                              thumbnails: environment.thumbnails)
            .navigationTitle("Recently Deleted")
    }
}

private struct RecentlyDeletedScreen: View {
    let environment: AppEnvironment
    @ObservedObject var photos: PhotoLibrary
    /// Observed for `generation`, which a cache clear bumps so the rows load their frames again.
    @ObservedObject var thumbnails: ThumbnailProvider

    @StateObject private var model = RecentlyDeletedModel()
    @State private var confirmation: TrashConfirmation?
    @State private var observationRun = 0

    var body: some View {
        List {
            if let notice = model.notice {
                Section {
                    Text(notice)
                }
            }
            if !model.photosAuthorized {
                Section {
                    Text("Without full access to Photos the app cannot tell whether an original is still "
                         + "there, so every video here is treated as the only copy.")
                        .foregroundStyle(.secondary)
                }
            }
            content
        }
        .task(id: observationRun) {
            await model.observe(database: environment.database, layout: environment.layout,
                                vault: environment.vault)
        }
        .onReceive(photos.$status) { status in
            model.refreshOriginals(authorized: status == .authorized)
        }
        .onReceive(photos.$videos) { _ in
            model.refreshOriginals(authorized: photos.status == .authorized)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Empty", role: .destructive) {
                    confirmation = model.confirmation(for: model.items.map(\.id), emptying: true)
                }
                .disabled(model.items.isEmpty || model.busy)
            }
        }
        .alert(confirmation?.title ?? "", isPresented: confirmationShown, presenting: confirmation) { shown in
            Button(shown.actionTitle, role: .destructive) {
                model.purge(confirmed: shown)
            }
            Button("Cancel", role: .cancel) {}
        } message: { shown in
            Text(shown.message)
        }
    }

    @ViewBuilder
    private var content: some View {
        if model.indexFailed {
            Section {
                Text("The vault index could not be read, so this list has stopped updating.")
                Button("Try Again") {
                    observationRun += 1
                }
            }
        }
        if !model.loaded {
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Looking for deleted videos…")
                }
            }
        } else if model.items.isEmpty {
            Section {
                Text("Nothing in Recently Deleted.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Section {
                ForEach(model.items) { item in
                    TrashedItemRow(item: item, original: model.original(of: item),
                                   source: model.thumbnailSource(for: item),
                                   thumbnails: thumbnails,
                                   generation: thumbnails.generation,
                                   onRestore: { model.restore(item) },
                                   onDelete: { confirmation = model.confirmation(for: [item.id], emptying: false) })
                }
            } footer: {
                Text("Videos are removed for good \(TrashPolicy.keepDays) days after they were deleted, "
                     + "the next time the app opens.")
            }
            .disabled(model.busy)
        }
    }

    private var confirmationShown: Binding<Bool> {
        Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } })
    }
}

private enum OriginalStatus: Equatable {
    case inPhotos
    case gone
    /// No full Photos access: the app cannot look.
    case unknown

    var isOnlyCopy: Bool { self != .inPhotos }
}

private struct TrashedItem: Identifiable {
    let record: ItemRecord
    let trashedAt: Date

    var id: UUID { record.sidecar.itemID }
    var sidecar: Sidecar { record.sidecar }
    var name: String { sidecar.originalFilename }
    var vaultBytes: Int64 { sidecar.renditions.reduce(0) { $0 + $1.masterSize } }
    /// Only a backup of every rendition's own original covers the video, as on the Delete screen.
    var backup: BackupSummary? { DeletionEligibility.backup(of: sidecar) }
}

private enum TrashThumbnailSource: Equatable {
    case vault(itemID: UUID, master: URL, rendition: Rendition, fallback: PHAsset?)
    case photo(PHAsset)
    case blank
}

private struct TrashConfirmation: Identifiable {
    let id = UUID()
    let itemIDs: [UUID]
    /// Compared again when the owner confirms: an only copy the dialog did not count as one
    /// means the words no longer hold.
    let onlyCopyIDs: Set<UUID>
    let title: String
    let message: String
    let actionTitle: String
}

@MainActor
private final class RecentlyDeletedModel: ObservableObject {
    @Published private(set) var items: [TrashedItem] = []
    @Published private(set) var loaded = false
    @Published private(set) var indexFailed = false
    @Published private(set) var busy = false
    @Published private(set) var notice: String?
    @Published private(set) var photosAuthorized = false
    @Published private(set) var assets: [String: PHAsset] = [:]

    private var layout: VaultLayout?
    private var vault: VaultWriter?

    /// Runs until the view's task is cancelled, which ends the stream.
    func observe(database: GalleryDatabase, layout: VaultLayout, vault: VaultWriter) async {
        self.layout = layout
        self.vault = vault
        indexFailed = false
        for await records in database.observeItems() {
            apply(records)
        }
        if !Task.isCancelled {
            indexFailed = true
        }
    }

    func refreshOriginals(authorized: Bool) {
        photosAuthorized = authorized
        // Fetching without full access could raise the system prompt.
        guard authorized else {
            assets = [:]
            return
        }
        let identifiers = items.compactMap(\.sidecar.photosLocalIdentifier)
        guard !identifiers.isEmpty else {
            assets = [:]
            return
        }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        let found = result.objects(at: IndexSet(integersIn: 0..<result.count))
        assets = Dictionary(found.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// A recorded deletion wins over Photos still listing the asset: that is the cautious answer.
    func original(of item: TrashedItem) -> OriginalStatus {
        guard item.sidecar.renditions.allSatisfy({ $0.originalDeletedAt == nil }),
              let identifier = item.sidecar.photosLocalIdentifier else {
            return .gone
        }
        guard photosAuthorized else { return .unknown }
        return assets[identifier] == nil ? .gone : .inPhotos
    }

    func thumbnailSource(for item: TrashedItem) -> TrashThumbnailSource {
        let asset = item.sidecar.photosLocalIdentifier.flatMap { assets[$0] }
        if let layout, let rendition = item.sidecar.playableRendition,
           let master = layout.masterURL(named: rendition.masterFilename,
                                         besideSidecarAt: item.record.sidecarRelativePath) {
            return .vault(itemID: item.id, master: master, rendition: rendition, fallback: asset)
        }
        if let asset {
            return .photo(asset)
        }
        return .blank
    }

    func restore(_ item: TrashedItem) {
        guard let vault, let layout, !busy else { return }
        let id = item.id
        let name = item.name
        let record = item.record
        busy = true
        notice = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<[RenditionRole], Error> in
                Result {
                    try vault.restore(itemID: id)
                    // The writer restores an item that still has some of its files, so the owner
                    // hears here which one is gone.
                    return record.sidecar.renditions.filter { rendition in
                        guard let master = layout.masterURL(named: rendition.masterFilename,
                                                            besideSidecarAt: record.sidecarRelativePath)
                        else { return true }
                        return !FileManager.default.fileExists(atPath: master.path)
                    }.map(\.role)
                }
            }.value
            busy = false
            switch result {
            case .failure(let error):
                notice = "\(name) could not be restored: \(error.localizedDescription)"
            case .success(let missing) where !missing.isEmpty:
                let which = missing.contains(.edited) && missing.contains(.original)
                    ? "some of its files are"
                    : missing.contains(.edited) ? "its edited version is" : "its original version is"
                notice = "\(name) is back in the library, but \(which) missing from the vault. "
                    + "Vault health in Storage lists it."
            case .success:
                break
            }
        }
    }

    func confirmation(for ids: [UUID], emptying: Bool) -> TrashConfirmation {
        let wanted = Set(ids)
        let chosen = items.filter { wanted.contains($0.id) }
        let statuses = chosen.map { original(of: $0) }
        let onlyCopyIDs = Set(zip(chosen, statuses).filter { $0.1.isOnlyCopy }.map { $0.0.id })
        if !emptying || chosen.count == 1, let item = chosen.first, let status = statuses.first {
            return TrashConfirmation(itemIDs: [item.id], onlyCopyIDs: onlyCopyIDs,
                                     title: "Delete “\(item.name)” now?",
                                     message: Self.message(for: item, status: status),
                                     actionTitle: status.isOnlyCopy ? "Delete Only Copy" : "Delete Now")
        }
        let backedUp = zip(chosen, statuses).filter { $0.1.isOnlyCopy && $0.0.backup != nil }.count
        let gone = statuses.filter { $0 == .gone }.count
        let unknown = statuses.filter { $0 == .unknown }.count
        return TrashConfirmation(itemIDs: chosen.map(\.id), onlyCopyIDs: onlyCopyIDs,
                                 title: "Delete \(Self.videos(chosen.count)) now?",
                                 message: Self.emptyMessage(count: chosen.count, gone: gone, unknown: unknown,
                                                            backedUp: backedUp),
                                 actionTitle: onlyCopyIDs.isEmpty ? "Delete All" : "Delete All, Including Only Copies")
    }

    func purge(confirmed: TrashConfirmation) {
        guard let vault else { return }
        guard !busy else {
            notice = "The last change was still being saved, so nothing was deleted. Try again in a moment."
            return
        }
        // What the owner agreed to must still be true: an original deleted in Photos while the
        // dialog was up would turn a removable file into the only copy.
        let current = confirmation(for: confirmed.itemIDs, emptying: confirmed.itemIDs.count > 1)
        guard current.onlyCopyIDs.isSubset(of: confirmed.onlyCopyIDs) else {
            notice = "The list changed while you were deciding: a video is now the only copy that was not "
                + "counted as one. Nothing was deleted; check the list and try again."
            return
        }
        let ids = current.itemIDs
        let names = Dictionary(items.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        busy = true
        notice = nil
        Task {
            let failures = await Task.detached(priority: .userInitiated) { () -> [String] in
                var failures: [String] = []
                for id in ids {
                    do {
                        try vault.purge(itemID: id)
                    } catch {
                        failures.append("\(names[id] ?? id.uuidString): \(error.localizedDescription)")
                    }
                }
                return failures
            }.value
            busy = false
            if !failures.isEmpty {
                notice = "Not everything was deleted. " + failures.joined(separator: " ")
            }
        }
    }

    private func apply(_ records: [ItemRecord]) {
        items = records
            .compactMap { record in
                record.sidecar.trashedAt.map { TrashedItem(record: record, trashedAt: $0) }
            }
            .sorted { $0.trashedAt > $1.trashedAt }
        loaded = true
        refreshOriginals(authorized: photosAuthorized)
    }

    private static func message(for item: TrashedItem, status: OriginalStatus) -> String {
        switch status {
        case .inPhotos:
            return "Its converted file is removed from the vault. The original is still in Photos and stays there."
        case .gone, .unknown:
            var text = status == .gone
                ? "Its original is no longer in Photos, so the vault holds the only copy of this video on this phone."
                : "The app cannot see your Photos library, so it cannot tell whether the original is still "
                    + "there. Treat this as the only copy of the video on this phone."
            text += " Deleting it cannot be undone, and the video cannot be recovered."
            if let backup = item.backup {
                text += " Its original was backed up on \(backup.pcText) on \(Self.day(backup.backedUpAt)); "
                    + "that backup is not touched."
            }
            return text
        }
    }

    /// `gone`: originals known to be gone. `unknown`: originals the app cannot look for. Both
    /// count as only copies, but only the first is stated as fact.
    private static func emptyMessage(count: Int, gone: Int, unknown: Int, backedUp: Int) -> String {
        let onlyCopies = gone + unknown
        guard onlyCopies > 0 else {
            return "All \(count) still have their original in Photos, which stays there. Only their converted "
                + "files are removed from the vault."
        }
        var sentences: [String] = []
        if gone == count {
            sentences.append("All \(count) are the only copy of their video: their originals are no longer in Photos.")
        } else if gone == 1 {
            sentences.append("1 of the \(count) is the only copy of its video: its original is no longer in Photos.")
        } else if gone > 1 {
            sentences.append("\(gone) of the \(count) are the only copy of their video: their originals are no "
                             + "longer in Photos.")
        }
        if unknown == count {
            sentences.append("The app cannot see your Photos library, so it cannot tell whether any of their "
                             + "originals are still there. Treat all \(count) as the only copy of their video.")
        } else if unknown == 1 {
            sentences.append("The app cannot see your Photos library, so for 1 of the \(count) it cannot tell "
                             + "whether the original is still there. Treat it as the only copy.")
        } else if unknown > 1 {
            sentences.append("The app cannot see your Photos library, so for \(unknown) of the \(count) it cannot "
                             + "tell whether the originals are still there. Treat them as only copies.")
        }
        var text = sentences.joined(separator: " ")
        text += onlyCopies == 1
            ? " That video cannot be recovered after this, and this cannot be undone."
            : " Those \(onlyCopies) videos cannot be recovered after this, and this cannot be undone."
        let rest = count - onlyCopies
        if rest > 0 {
            text += rest == 1
                ? " The other one still has its original in Photos."
                : " The other \(rest) still have their originals in Photos."
        }
        if backedUp > 0 {
            text += backedUp == 1
                ? " 1 of the only copies had its original backed up on a PC; that backup is not touched."
                : " \(backedUp) of the only copies had their originals backed up on a PC; those backups are "
                    + "not touched."
        }
        return text
    }

    private static func day(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }

    private static func videos(_ count: Int) -> String {
        count == 1 ? "1 video" : "\(count) videos"
    }
}

private struct TrashedItemRow: View {
    let item: TrashedItem
    let original: OriginalStatus
    let source: TrashThumbnailSource
    let thumbnails: ThumbnailProvider
    let generation: Int
    let onRestore: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                TrashThumbnail(source: source, thumbnails: thumbnails, generation: generation)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(details)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Text(removal)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(originalText)
                        .font(.footnote)
                        .foregroundStyle(original.isOnlyCopy ? Color.orange : Color.secondary)
                    if let backup = item.backup {
                        Text("Original was backed up on \(backup.pcText) on "
                             + backup.backedUpAt.formatted(date: .abbreviated, time: .omitted))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                Button("Restore", action: onRestore)
                    .buttonStyle(.bordered)
                Button("Delete Now", role: .destructive, action: onDelete)
                    .buttonStyle(.bordered)
            }
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    private var details: String {
        let date = item.sidecar.captureDate?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown date"
        return "\(date) · \(ByteCountFormatter.string(fromByteCount: item.vaultBytes, countStyle: .file))"
    }

    private var removal: String {
        let date = TrashPolicy.removalDate(trashedAt: item.trashedAt)
        let now = Date()
        if TrashPolicy.isExpired(trashedAt: item.trashedAt, now: now) {
            return "Removed for good the next time the app opens"
        }
        let days = Int((date.timeIntervalSince(now) / 86_400).rounded(.up))
        let left = days == 1 ? "1 day" : "\(days) days"
        return "Removed on \(date.formatted(date: .abbreviated, time: .omitted)) (\(left) left)"
    }

    private var originalText: String {
        switch original {
        case .inPhotos: return "Original still in Photos"
        case .gone: return "Only copy: the original is no longer in Photos"
        case .unknown: return "Treated as the only copy: Photos cannot be checked"
        }
    }
}

private struct TrashThumbnail: View {
    private static let side: CGFloat = 56

    let source: TrashThumbnailSource
    let thumbnails: ThumbnailProvider
    let generation: Int
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    private struct LoadKey: Equatable {
        var source: TrashThumbnailSource
        var generation: Int
    }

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
            .task(id: LoadKey(source: source, generation: generation)) {
                await load()
            }
    }

    private func load() async {
        let pixels = Self.side * displayScale
        let size = CGSize(width: pixels, height: pixels)
        switch source {
        case .vault(let itemID, let master, let rendition, let fallback):
            if let next = await thumbnails.vaultThumbnail(itemID: itemID, master: master, rendition: rendition) {
                image = next
            } else if let fallback {
                for await next in thumbnails.photoThumbnails(for: fallback, pixelSize: size) {
                    image = next
                }
            } else {
                image = nil
            }
        case .photo(let asset):
            for await next in thumbnails.photoThumbnails(for: asset, pixelSize: size) {
                image = next
            }
        case .blank:
            image = nil
        }
    }
}
