import Photos
import SwiftUI
import UIKit
import GalleryCore

/// The Library tab: every video, or the owner's albums.
struct LibraryGridView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var thumbnails: ThumbnailProvider

    @State private var section: LibrarySection = .all
    @State private var selecting = false

    var body: some View {
        Group {
            switch section {
            case .all:
                LibraryVideoGrid(model: model, thumbnails: thumbnails, albumID: nil) { selecting = $0 }
            case .albums:
                AlbumsView(model: model, thumbnails: thumbnails)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("Show", selection: $section) {
                Text("All").tag(LibrarySection.all)
                Text("Albums").tag(LibrarySection.albums)
            }
            .pickerStyle(.segmented)
            // Switching sections rebuilds the grid, which would drop the selection without a word.
            .disabled(selecting)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color(uiColor: .systemBackground))
        }
    }
}

private enum LibrarySection: Hashable {
    case all, albums
}

/// The grid for the whole library or for one album.
struct LibraryVideoGrid: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var thumbnails: ThumbnailProvider
    let albumID: String?
    private let selectingChanged: ((Bool) -> Void)?
    @Environment(\.displayScale) private var displayScale

    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var viewing: ViewerRequest?
    @State private var converting: ConvertRequest?

    private static let spacing: CGFloat = 2
    private let columns = Array(repeating: GridItem(.flexible(), spacing: LibraryVideoGrid.spacing), count: 3)

    init(model: LibraryModel, thumbnails: ThumbnailProvider, albumID: String?,
         selectingChanged: ((Bool) -> Void)? = nil) {
        _model = ObservedObject(wrappedValue: model)
        _thumbnails = ObservedObject(wrappedValue: thumbnails)
        self.albumID = albumID
        self.selectingChanged = selectingChanged
    }

    var body: some View {
        let shown = model.arranged(inAlbum: albumID)
        Group {
            if model.indexFailed {
                ContentUnavailableView {
                    Label("Library unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("The library index could not be read.")
                } actions: {
                    Button("Try again") {
                        model.retryIndex()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                grid(shown)
            }
        }
        .navigationTitle(selecting ? selectionTitle(in: shown) : title)
        .toolbar {
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { endSelection() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    let selectable = selectableIDs(in: shown)
                    if !selectable.isEmpty, selectable.isSubset(of: selection) {
                        Button("Deselect All") { selection.subtract(selectable) }
                    } else {
                        Button("Select All") { selection.formUnion(selectable) }
                            .disabled(selectable.isEmpty)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Convert…") {
                        converting = ConvertRequest(assets: selectedAssets(in: shown))
                    }
                    .disabled(selectedAssets(in: shown).isEmpty)
                }
            }
            if !selecting {
                ToolbarItem(placement: .topBarTrailing) {
                    sortMenu
                }
            }
        }
        .fullScreenCover(item: $viewing) { request in
            ViewerScreen(entries: request.entries, start: request.start, model: model)
        }
        .sheet(item: $converting) { request in
            ConvertSheet(assets: request.assets) {
                endSelection()
            }
        }
        .sensoryFeedback(.selection, trigger: selection)
        .onChange(of: selecting) { _, now in
            selectingChanged?(now)
        }
    }

    private func grid(_ shown: [LibraryEntry]) -> some View {
        GeometryReader { proxy in
            let side = max(1, (proxy.size.width - Self.spacing * 2) / 3)
            let pixelSize = CGSize(width: side * displayScale, height: side * displayScale)
            ScrollView {
                VStack(spacing: 0) {
                    FilterChips(selection: $model.filter)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                    if model.sort == .largest, !model.sizeProgress.isComplete {
                        SizeProgressRow(progress: model.sizeProgress)
                            .padding(.horizontal)
                            .padding(.bottom, 8)
                    }
                    if shown.isEmpty {
                        Text(emptyMessage)
                            .foregroundStyle(.secondary)
                            .padding(.top, 48)
                    } else {
                        LazyVGrid(columns: columns, spacing: Self.spacing) {
                            ForEach(shown) { entry in
                                let selectable = asset(for: entry) != nil
                                let selected = selection.contains(entry.id)
                                LibraryCell(entry: entry, source: model.thumbnailSource(for: entry),
                                            size: model.byteSize(of: entry),
                                            fullyConverted: model.isFullyConverted(entry),
                                            thumbnails: thumbnails, pixelSize: pixelSize,
                                            generation: thumbnails.generation)
                                    .overlay(alignment: .topLeading) {
                                        if selecting, selectable {
                                            SelectionMark(selected: selected)
                                        }
                                    }
                                    .opacity(selecting && !selectable ? 0.4 : 1)
                                    // A NavigationLink would still open the item when a long press ends.
                                    .onTapGesture { tap(entry, in: shown) }
                                    .onLongPressGesture(minimumDuration: 0.4) { startSelection(with: entry) }
                                    .onAppear { model.loadSize(of: entry) }
                                    .accessibilityAddTraits(.isButton)
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                    .accessibilityAction(named: "Select") { startSelection(with: entry) }
                            }
                        }
                    }
                }
            }
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort", selection: $model.sort) {
                Text("Newest").tag(LibrarySort.newest)
                Text("Largest First").tag(LibrarySort.largest)
            }
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }
    }

    private var title: String {
        guard let albumID else { return "Library" }
        return model.albums.first { $0.id == albumID }?.title ?? "Album"
    }

    private func selectedAssets(in shown: [LibraryEntry]) -> [PHAsset] {
        shown.filter { selection.contains($0.id) }.compactMap(asset(for:))
    }

    /// What is on screen now, the current album and filter, that can be sent for conversion.
    private func selectableIDs(in shown: [LibraryEntry]) -> Set<String> {
        Set(shown.filter { asset(for: $0) != nil }.map(\.id))
    }

    private func selectionTitle(in shown: [LibraryEntry]) -> String {
        let count = selectedAssets(in: shown).count
        return count == 0 ? "Select Videos" : "\(count) Selected"
    }

    /// Only a video still in Photos can be converted; a vault-only item has nothing to send.
    private func asset(for entry: LibraryEntry) -> PHAsset? {
        switch entry {
        case .inPhotos(let photo):
            return model.asset(localIdentifier: photo.localIdentifier)
        case .converted(let sidecar, let originalStillInPhotos):
            guard originalStillInPhotos, let identifier = sidecar.photosLocalIdentifier else { return nil }
            return model.asset(localIdentifier: identifier)
        }
    }

    private func tap(_ entry: LibraryEntry, in shown: [LibraryEntry]) {
        guard selecting else {
            viewing = ViewerRequest(entries: shown, start: entry.id)
            return
        }
        guard asset(for: entry) != nil else { return }
        if selection.contains(entry.id) {
            selection.remove(entry.id)
        } else {
            selection.insert(entry.id)
        }
    }

    private func startSelection(with entry: LibraryEntry) {
        guard asset(for: entry) != nil else { return }
        selecting = true
        selection.insert(entry.id)
    }

    private func endSelection() {
        selecting = false
        selection = []
    }

    private var emptyMessage: String {
        switch model.filter {
        case .all: return albumID == nil ? "No videos yet." : "No videos in this album."
        case .inPhotos: return "No unconverted videos in Photos."
        case .converted: return "Nothing converted yet."
        }
    }
}

/// The list as it was when the video was tapped, so the viewer pages in that order while the
/// library keeps changing underneath.
/// The sheet is handed its videos with the request: a sheet shown by a flag is built from the
/// state as it was before the tap, and opened on an empty selection.
private struct ConvertRequest: Identifiable {
    let id = UUID()
    let assets: [PHAsset]
}

private struct ViewerRequest: Identifiable {
    let id = UUID()
    let entries: [LibraryEntry]
    let start: LibraryEntry.ID
}

private struct SelectionMark: View {
    let selected: Bool

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, selected ? Color.accentColor : Color.black.opacity(0.25))
            .shadow(radius: 2)
            .padding(5)
            .accessibilityHidden(true)
    }
}

private struct FilterChips: View {
    @Binding var selection: LibraryFilter

    var body: some View {
        HStack(spacing: 8) {
            chip("All", .all)
            chip("In Photos", .inPhotos)
            chip("Converted", .converted)
            Spacer(minLength: 0)
        }
    }

    private func chip(_ title: String, _ filter: LibraryFilter) -> some View {
        let selected = selection == filter
        return Button {
            selection = filter
        } label: {
            Text(title)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(selected ? Color.accentColor : Color(uiColor: .secondarySystemFill), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SizeProgressRow: View {
    let progress: SizeProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: Double(progress.known), total: Double(max(progress.total, 1)))
            Text("Reading sizes: \(progress.known) of \(progress.total)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct LibraryCell: View {
    let entry: LibraryEntry
    let source: ThumbnailSource
    let size: Int64?
    let fullyConverted: Bool
    let thumbnails: ThumbnailProvider
    let pixelSize: CGSize
    let generation: Int

    var body: some View {
        Rectangle()
            .fill(Color(uiColor: .secondarySystemBackground))
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                EntryThumbnail(source: source, thumbnails: thumbnails, pixelSize: pixelSize,
                               generation: generation)
            }
            .clipped()
            .overlay(alignment: .bottom) {
                HStack(spacing: 2) {
                    if let size {
                        Text(size.formatted(.byteCount(style: .file)))
                    }
                    Spacer(minLength: 0)
                    Text(DurationText.format(entry.durationSeconds))
                }
                .font(.caption2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .foregroundStyle(.white)
                .shadow(radius: 2)
                .padding(4)
            }
            .overlay(alignment: .topTrailing) {
                badges
            }
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var badges: some View {
        if case .converted(_, let originalStillInPhotos) = entry {
            HStack(spacing: 3) {
                if originalStillInPhotos {
                    badge("Original still in Photos", systemImage: "photo.on.rectangle")
                }
                // An edited video with one of its two versions converted is not done yet.
                if fullyConverted {
                    badge("Converted", systemImage: "checkmark.seal.fill")
                }
            }
            .padding(4)
        }
    }

    private func badge(_ title: String, systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(4)
            .background(Color.black.opacity(0.45), in: Circle())
            .accessibilityLabel(title)
    }
}

/// A video's picture, filling whatever frame it is given; the caller clips it.
struct EntryThumbnail: View {
    let source: ThumbnailSource
    let thumbnails: ThumbnailProvider
    let pixelSize: CGSize
    let generation: Int

    @State private var image: UIImage? = nil
    @State private var shownGeneration: Int? = nil

    private struct LoadKey: Equatable {
        var source: ThumbnailSource
        var pixelSize: CGSize
        var generation: Int
    }

    init(source: ThumbnailSource, thumbnails: ThumbnailProvider, pixelSize: CGSize, generation: Int) {
        self.source = source
        self.thumbnails = thumbnails
        self.pixelSize = pixelSize
        self.generation = generation
    }

    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .task(id: LoadKey(source: source, pixelSize: pixelSize, generation: generation)) {
                await load()
            }
    }

    private func load() async {
        // After a cache clear the old picture must not stand in for the regenerated one.
        if shownGeneration != generation {
            image = nil
            shownGeneration = generation
        }
        switch source {
        case .photo(let asset):
            for await next in thumbnails.photoThumbnails(for: asset, pixelSize: pixelSize) {
                image = next
            }
        case .vault(let itemID, let master, let rendition):
            if let next = await thumbnails.vaultThumbnail(itemID: itemID, master: master, rendition: rendition) {
                image = next
            }
        case .missing:
            image = nil
        }
    }
}

enum DurationText {
    static func format(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = total / 60 % 60
        let rest = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }
}
