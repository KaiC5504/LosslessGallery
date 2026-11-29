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

/// An album as the library shows it: its videos in Photos plus converted ones that remember it.
struct AlbumSummary: Identifiable {
    let album: AlbumRef
    let count: Int
    let cover: LibraryEntry

    var id: String { album.id }
}

/// How many of the library's videos in Photos have a known size.
struct SizeProgress: Equatable {
    var known = 0
    var total = 0

    var isComplete: Bool { known >= total }
}

private struct KnownSize {
    let modified: Date?
    let bytes: Int64?
}

private struct FoundSize: Sendable {
    let id: String
    let modified: Date?
    let bytes: Int64?
}

private struct KnownVersion {
    let modified: Date?
    let version: PhotosVersion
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
    @Published var sort: LibrarySort = .newest {
        didSet {
            guard sort != oldValue else { return }
            arrangedCache = [:]
            if sort == .largest {
                queueAllSizes()
            } else {
                // Tiles on screen still ask for theirs through `urgentSizes`.
                backlogSizes.removeAll()
                backlogSet.removeAll()
                backlogNext = 0
            }
        }
    }
    @Published private(set) var albums: [AlbumRef] = []
    /// False until Photos' albums have been read once, so an empty list is not mistaken for none.
    @Published private(set) var albumsLoaded = false
    @Published private(set) var sizeProgress = SizeProgress()
    /// The index stream ended, so the vault part of the library has stopped updating.
    @Published private(set) var indexFailed = false

    private let photos: PhotoLibrary
    private let database: GalleryDatabase
    private let layout: VaultLayout
    private let sizes: AssetSizes
    private var photoRefs: [PhotoRef] = []
    private var assets: [String: PHAsset] = [:]
    private var records: [UUID: ItemRecord] = [:]
    private var sidecars: [Sidecar] = []
    /// The item each Photos video converts into, an untrashed one when there are two.
    private var sidecarsByPhoto: [String: Sidecar] = [:]
    /// Reading an asset's resources is too slow to repeat per tile and render. Any change to them
    /// moves the modification date; iOS also moves it on its own, which only costs a fresh read.
    private var knownVersions: [String: KnownVersion] = [:]
    /// `entries` without the filter, which album counts and covers ignore.
    private var allEntries: [LibraryEntry] = []
    private var photosSubscription: AnyCancellable?
    private var albumsSubscription: AnyCancellable?
    private var albumsLoadedSubscription: AnyCancellable?
    private var observation: Task<Void, Never>?

    // Grids read these from `body`, so they are worked out once per change rather than per render.
    private var arrangedCache: [String: [LibraryEntry]] = [:]
    private var summaryCache: [AlbumSummary]?

    private var knownSizes: [String: KnownSize] = [:]
    private var urgentSizes: [String] = []
    private var backlogSizes: [String] = []
    private var backlogNext = 0
    private var backlogSet: Set<String> = []
    private var sizePump: Task<Void, Never>?
    private var sizesUnshown = false

    init(photos: PhotoLibrary, database: GalleryDatabase, layout: VaultLayout, sizes: AssetSizes = AssetSizes()) {
        self.photos = photos
        self.database = database
        self.layout = layout
        self.sizes = sizes
        photosSubscription = photos.$videos.sink { [weak self] videos in
            self?.applyPhotos(videos)
        }
        albumsSubscription = photos.$albums.sink { [weak self] albums in
            self?.applyAlbums(albums)
        }
        albumsLoadedSubscription = photos.$albumsLoaded.sink { [weak self] loaded in
            self?.albumsLoaded = loaded
        }
        observeIndex()
    }

    func retryIndex() {
        observeIndex()
    }

    func asset(localIdentifier: String) -> PHAsset? {
        assets[localIdentifier]
    }

    /// The name the vault keeps for a video, for when Photos no longer has it.
    func vaultFilename(photosLocalIdentifier: String) -> String? {
        sidecarsByPhoto[photosLocalIdentifier]?.originalFilename
    }

    /// The queue's rule (`ConversionCoverage`): every rendition Photos has now is converted, or,
    /// with the original gone from Photos, every one the vault holds.
    func isFullyConverted(_ entry: LibraryEntry) -> Bool {
        guard case .converted(let sidecar, let originalStillInPhotos) = entry else { return false }
        guard originalStillInPhotos, let identifier = sidecar.photosLocalIdentifier,
              let asset = assets[identifier] else {
            return ConversionCoverage.isFullyConverted(sidecar, photos: nil)
        }
        return ConversionCoverage.isFullyConverted(sidecar, photos: photosVersion(of: asset))
    }

    private func photosVersion(of asset: PHAsset) -> PhotosVersion {
        let id = asset.localIdentifier
        let modified = asset.modificationDate
        if let known = knownVersions[id], known.modified == modified {
            return known.version
        }
        // The same reading the queue judges by.
        let version = OriginalReader.photosVersion(of: asset)
        knownVersions[id] = KnownVersion(modified: modified, version: version)
        return version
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

    /// The filtered library, or one album of it, in the chosen order, with the sizes known so far.
    /// An album that has gone from Photos is empty.
    func arranged(inAlbum albumID: String?) -> [LibraryEntry] {
        let key = albumID ?? ""
        if let cached = arrangedCache[key] {
            return cached
        }
        var scope: AlbumScope?
        if let albumID {
            guard let album = albums.first(where: { $0.id == albumID }) else { return [] }
            scope = AlbumScope(title: album.title, photoIdentifiers: photos.identifiers(inAlbum: albumID))
        }
        let result = LibraryArrange.arrange(withKnownSizes(entries), sort: sort, album: scope)
        arrangedCache[key] = result
        return result
    }

    /// Albums with at least one video to show, in Photos' title order.
    func albumSummaries() -> [AlbumSummary] {
        if let summaryCache {
            return summaryCache
        }
        let found = albums.compactMap { album -> AlbumSummary? in
            let scope = AlbumScope(title: album.title, photoIdentifiers: photos.identifiers(inAlbum: album.id))
            let members = LibraryArrange.arrange(allEntries, sort: .newest, album: scope)
            guard let cover = members.first else { return nil }
            return AlbumSummary(album: album, count: members.count, cover: cover)
        }
        summaryCache = found
        return found
    }

    /// The vault's picture of a video, for when Photos no longer has it.
    func vaultThumbnailSource(photosLocalIdentifier: String) -> ThumbnailSource {
        guard let sidecar = sidecarsByPhoto[photosLocalIdentifier], let master = playableMaster(of: sidecar) else {
            return .missing
        }
        return .vault(itemID: sidecar.itemID, master: master.url, rendition: master.rendition)
    }

    /// A converted video's size is its vault files'; one in Photos is known once it has been read.
    func byteSize(of entry: LibraryEntry) -> Int64? {
        guard case .inPhotos(let photo) = entry else { return entry.byteSize }
        return knownSizes[photo.localIdentifier]?.bytes
    }

    /// Called as a tile appears. The latest requests are served first, so what is on screen
    /// wins over tiles already scrolled past.
    func loadSize(of entry: LibraryEntry) {
        guard case .inPhotos(let photo) = entry, knownSizes[photo.localIdentifier] == nil else { return }
        urgentSizes.append(photo.localIdentifier)
        if urgentSizes.count > 200 {
            urgentSizes.removeFirst(urgentSizes.count - 200)
        }
        startSizePump()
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
        var changed: [String] = []
        photoRefs = videos.map { asset in
            let id = asset.localIdentifier
            byID[id] = asset
            if let known = knownSizes[id], known.modified != asset.modificationDate {
                changed.append(id)
            }
            return PhotoRef(localIdentifier: id, captureDate: asset.creationDate,
                            durationSeconds: asset.duration)
        }
        assets = byID
        knownSizes = knownSizes.filter { byID[$0.key] != nil }
        knownVersions = knownVersions.filter { byID[$0.key] != nil }
        for id in changed {
            knownSizes[id] = nil
        }
        rebuild()
        // Their sizes were wanted before, and an edit in Photos can change them.
        for id in changed {
            queueSize(id)
        }
    }

    private func applyIndex(_ records: [ItemRecord]) {
        self.records = Dictionary(records.map { ($0.sidecar.itemID, $0) }, uniquingKeysWith: { first, _ in first })
        sidecars = records.map(\.sidecar)
        var byPhoto: [String: Sidecar] = [:]
        for sidecar in sidecars {
            guard let id = sidecar.photosLocalIdentifier else { continue }
            if let kept = byPhoto[id], kept.trashedAt == nil { continue }
            byPhoto[id] = sidecar
        }
        sidecarsByPhoto = byPhoto
        rebuild()
    }

    private func applyAlbums(_ albums: [AlbumRef]) {
        self.albums = albums
        arrangedCache = [:]
        summaryCache = nil
    }

    private func rebuild() {
        allEntries = LibraryMerge.merge(photos: photoRefs, vault: sidecars, filter: .all)
        entries = filter == .all ? allEntries : LibraryMerge.merge(photos: photoRefs, vault: sidecars, filter: filter)
        arrangedCache = [:]
        summaryCache = nil
        updateSizeProgress()
        if sort == .largest { queueAllSizes() }
    }

    private func withKnownSizes(_ list: [LibraryEntry]) -> [LibraryEntry] {
        list.map { entry in
            guard case .inPhotos(var photo) = entry, let known = knownSizes[photo.localIdentifier] else { return entry }
            photo.byteSize = known.bytes
            return .inPhotos(photo)
        }
    }

    private func updateSizeProgress() {
        var progress = SizeProgress()
        for case .inPhotos(let photo) in allEntries {
            progress.total += 1
            if knownSizes[photo.localIdentifier] != nil {
                progress.known += 1
            }
        }
        if progress != sizeProgress {
            sizeProgress = progress
        }
    }

    /// Sorting by size needs every one; they are read behind whatever tiles ask for.
    private func queueAllSizes() {
        for case .inPhotos(let photo) in allEntries {
            queueSize(photo.localIdentifier)
        }
    }

    private func queueSize(_ id: String) {
        guard knownSizes[id] == nil, backlogSet.insert(id).inserted else { return }
        backlogSizes.append(id)
        startSizePump()
    }

    private func startSizePump() {
        guard sizePump == nil else { return }
        sizePump = Task { [weak self] in
            await self?.pumpSizes()
        }
    }

    /// Results are shown a few times a second rather than per batch, because each showing
    /// re-sorts the grid.
    private func pumpSizes() async {
        let sizes = self.sizes
        var shownAt = ContinuousClock.now
        while true {
            let batch = nextSizeBatch(limit: 16)
            if batch.isEmpty { break }
            let found = await Self.lookUpSizes(batch, in: sizes)
            for item in found {
                knownSizes[item.id] = KnownSize(modified: item.modified, bytes: item.bytes)
            }
            sizesUnshown = true
            if ContinuousClock.now - shownAt >= .milliseconds(400) {
                showSizes()
                shownAt = ContinuousClock.now
            }
        }
        showSizes()
        sizePump = nil
    }

    private func nextSizeBatch(limit: Int) -> [SendableAsset] {
        var batch: [SendableAsset] = []
        var picked: Set<String> = []
        func take(_ id: String) {
            guard knownSizes[id] == nil, picked.insert(id).inserted, let asset = assets[id] else { return }
            batch.append(SendableAsset(asset: asset))
        }
        while batch.count < limit, let id = urgentSizes.popLast() {
            take(id)
        }
        while batch.count < limit, backlogNext < backlogSizes.count {
            let id = backlogSizes[backlogNext]
            backlogNext += 1
            backlogSet.remove(id)
            take(id)
        }
        if backlogNext == backlogSizes.count {
            backlogSizes.removeAll()
            backlogNext = 0
        }
        return batch
    }

    private func showSizes() {
        guard sizesUnshown else { return }
        sizesUnshown = false
        // Under Newest the order cannot change and tiles read `byteSize(of:)`, so re-arranging
        // thousands of entries a few times a second would buy nothing.
        if sort == .largest {
            arrangedCache = [:]
        }
        objectWillChange.send()
        updateSizeProgress()
    }

    /// AssetSizes bounds how many lookups run at once; the group only lets a batch overlap.
    private nonisolated static func lookUpSizes(_ batch: [SendableAsset], in sizes: AssetSizes) async -> [FoundSize] {
        await withTaskGroup(of: FoundSize.self) { group in
            for target in batch {
                group.addTask {
                    let asset = target.asset
                    let bytes = await sizes.size(of: asset)
                    return FoundSize(id: asset.localIdentifier, modified: asset.modificationDate, bytes: bytes)
                }
            }
            var found: [FoundSize] = []
            for await item in group {
                found.append(item)
            }
            return found
        }
    }
}
