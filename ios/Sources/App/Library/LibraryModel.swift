import Combine
import Foundation
import Photos
import GalleryCore
import GalleryStore

enum ThumbnailSource: Equatable {
    case photo(PHAsset)
    case vault(itemID: UUID, master: URL, rendition: Rendition)
    case missing
}

/// Every video once, from Photos and from the vault index, kept current as either changes.
@MainActor
final class LibraryModel: ObservableObject {
    @Published private(set) var entries: [LibraryEntry] = []
    @Published var filter: LibraryFilter = .all {
        didSet {
            if filter != oldValue { rebuild() }
        }
    }
    /// The index stream ended, so the vault part of the library has stopped updating.
    @Published private(set) var indexFailed = false

    private let database: GalleryDatabase
    private let layout: VaultLayout
    private var photoRefs: [PhotoRef] = []
    private var assets: [String: PHAsset] = [:]
    private var records: [UUID: ItemRecord] = [:]
    private var sidecars: [Sidecar] = []
    private var photosSubscription: AnyCancellable?
    private var observation: Task<Void, Never>?

    init(photos: PhotoLibrary, database: GalleryDatabase, layout: VaultLayout) {
        self.database = database
        self.layout = layout
        photosSubscription = photos.$videos.sink { [weak self] videos in
            self?.applyPhotos(videos)
        }
        observeIndex()
    }

    func retryIndex() {
        observeIndex()
    }

    func asset(localIdentifier: String) -> PHAsset? {
        assets[localIdentifier]
    }

    func playableMaster(of sidecar: Sidecar) -> (url: URL, rendition: Rendition)? {
        guard let record = records[sidecar.itemID],
              let rendition = sidecar.playableRendition,
              let url = layout.masterURL(named: rendition.masterFilename,
                                         besideSidecarAt: record.sidecarRelativePath)
        else { return nil }
        return (url, rendition)
    }

    func thumbnailSource(for entry: LibraryEntry) -> ThumbnailSource {
        switch entry {
        case .inPhotos(let photo):
            guard let asset = assets[photo.localIdentifier] else { return .missing }
            return .photo(asset)
        case .converted(let sidecar, _):
            guard let master = playableMaster(of: sidecar) else { return .missing }
            return .vault(itemID: sidecar.itemID, master: master.url, rendition: master.rendition)
        }
    }

    private func observeIndex() {
        observation?.cancel()
        indexFailed = false
        let stream = database.observeItems()
        observation = Task { [weak self] in
            for await latest in stream {
                self?.applyIndex(latest)
            }
            guard !Task.isCancelled else { return }
            self?.indexFailed = true
        }
    }

    private func applyPhotos(_ videos: [PHAsset]) {
        var byID: [String: PHAsset] = [:]
        byID.reserveCapacity(videos.count)
        photoRefs = videos.map { asset in
            byID[asset.localIdentifier] = asset
            return PhotoRef(localIdentifier: asset.localIdentifier, captureDate: asset.creationDate,
                            durationSeconds: asset.duration)
        }
        assets = byID
        rebuild()
    }

    private func applyIndex(_ records: [ItemRecord]) {
        self.records = Dictionary(records.map { ($0.sidecar.itemID, $0) }, uniquingKeysWith: { first, _ in first })
        sidecars = records.map(\.sidecar)
        rebuild()
    }

    private func rebuild() {
        entries = LibraryMerge.merge(photos: photoRefs, vault: sidecars, filter: filter)
    }
}
