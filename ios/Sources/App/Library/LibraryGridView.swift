import SwiftUI
import UIKit
import GalleryCore

struct LibraryGridView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var thumbnails: ThumbnailProvider
    @Environment(\.displayScale) private var displayScale

    private static let spacing: CGFloat = 2
    private let columns = Array(repeating: GridItem(.flexible(), spacing: LibraryGridView.spacing), count: 3)

    var body: some View {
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
                grid
            }
        }
        .navigationTitle("Library")
    }

    private var grid: some View {
        GeometryReader { proxy in
            let side = max(1, (proxy.size.width - Self.spacing * 2) / 3)
            let pixelSize = CGSize(width: side * displayScale, height: side * displayScale)
            ScrollView {
                VStack(spacing: 0) {
                    FilterChips(selection: $model.filter)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                    if model.entries.isEmpty {
                        Text(emptyMessage)
                            .foregroundStyle(.secondary)
                            .padding(.top, 48)
                    } else {
                        LazyVGrid(columns: columns, spacing: Self.spacing) {
                            ForEach(model.entries) { entry in
                                NavigationLink {
                                    ItemDetailView(entry: entry, model: model)
                                } label: {
                                    LibraryCell(entry: entry, source: model.thumbnailSource(for: entry),
                                                thumbnails: thumbnails, pixelSize: pixelSize,
                                                generation: thumbnails.generation)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
    }

    private var emptyMessage: String {
        switch model.filter {
        case .all: return "No videos yet."
        case .inPhotos: return "No unconverted videos in Photos."
        case .converted: return "Nothing converted yet."
        }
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

private struct LibraryCell: View {
    let entry: LibraryEntry
    let source: ThumbnailSource
    let thumbnails: ThumbnailProvider
    let pixelSize: CGSize
    let generation: Int

    @State private var image: UIImage?
    @State private var shownGeneration: Int?

    private struct LoadKey: Equatable {
        var source: ThumbnailSource
        var pixelSize: CGSize
        var generation: Int
    }

    var body: some View {
        Rectangle()
            .fill(Color(uiColor: .secondarySystemBackground))
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                Text(DurationText.format(entry.durationSeconds))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
                    .padding(4)
            }
            .overlay(alignment: .topTrailing) {
                badges
            }
            .contentShape(Rectangle())
            .task(id: LoadKey(source: source, pixelSize: pixelSize, generation: generation)) {
                await load()
            }
    }

    @ViewBuilder
    private var badges: some View {
        if case .converted(_, let originalStillInPhotos) = entry {
            HStack(spacing: 3) {
                if originalStillInPhotos {
                    badge("Original still in Photos", systemImage: "photo.on.rectangle")
                }
                badge("Converted", systemImage: "checkmark.seal.fill")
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
