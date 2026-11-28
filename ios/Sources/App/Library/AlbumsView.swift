import SwiftUI
import UIKit
import GalleryCore

/// The owner's Photos albums that have a video to show, each opening the grid for that album.
struct AlbumsView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var thumbnails: ThumbnailProvider
    @Environment(\.displayScale) private var displayScale

    private static let spacing: CGFloat = 16
    private let columns = Array(repeating: GridItem(.flexible(), spacing: AlbumsView.spacing), count: 2)

    init(model: LibraryModel, thumbnails: ThumbnailProvider) {
        _model = ObservedObject(wrappedValue: model)
        _thumbnails = ObservedObject(wrappedValue: thumbnails)
    }

    var body: some View {
        let albums = model.albumSummaries()
        Group {
            if !model.albumsLoaded {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if albums.isEmpty {
                ContentUnavailableView("No Albums", systemImage: "rectangle.stack",
                                       description: Text("Albums you make in Photos appear here once they hold a video."))
            } else {
                GeometryReader { proxy in
                    let side = max(1, (proxy.size.width - Self.spacing * 3) / 2)
                    let pixelSize = CGSize(width: side * displayScale, height: side * displayScale)
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 20) {
                            ForEach(albums) { summary in
                                NavigationLink {
                                    LibraryVideoGrid(model: model, thumbnails: thumbnails, albumID: summary.id)
                                } label: {
                                    AlbumTile(summary: summary, source: model.thumbnailSource(for: summary.cover),
                                              thumbnails: thumbnails, pixelSize: pixelSize,
                                              generation: thumbnails.generation)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(Self.spacing)
                    }
                }
            }
        }
        .navigationTitle("Albums")
    }
}

private struct AlbumTile: View {
    let summary: AlbumSummary
    let source: ThumbnailSource
    let thumbnails: ThumbnailProvider
    let pixelSize: CGSize
    let generation: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    EntryThumbnail(source: source, thumbnails: thumbnails, pixelSize: pixelSize,
                                   generation: generation)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.bottom, 4)
            Text(summary.album.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(summary.count, format: .number)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(spokenLabel))
        .accessibilityAddTraits(.isButton)
    }

    private var spokenLabel: String {
        let videos = summary.count == 1 ? "1 video" : "\(summary.count) videos"
        return "\(summary.album.title), \(videos)"
    }
}
