import Combine
import Foundation
import Photos

/// One of the owner's own albums in Photos. `videoCount` counts only what is in Photos now.
struct AlbumRef: Identifiable, Equatable {
    let id: String
    let title: String
    let videoCount: Int
}

@MainActor
final class PhotoLibrary: ObservableObject {
    @Published private(set) var status: PHAuthorizationStatus
    /// Newest first.
    @Published private(set) var videos: [PHAsset] = []
    /// Every user album, folders flattened, sorted by title. Albums with no video left in Photos
    /// stay listed, because converted videos whose originals were deleted still belong to them.
    @Published private(set) var albums: [AlbumRef] = []
    /// Set once the first album read has finished; `albums` is already filled when it turns true.
    @Published private(set) var albumsLoaded = false

    private var fetchResult: PHFetchResult<PHAsset>?
    private var relay: ChangeRelay?
    private var albumMembers: [String: Set<String>] = [:]
    private var albumsReload: Task<Void, Never>?
    private var albumsStale = false

    init() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        startIfAuthorized()
    }

    func requestAccess() async {
        status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        startIfAuthorized()
    }

    /// Access can be changed in Settings while the app is in the background.
    func refreshStatus() {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current != status {
            status = current
        }
        startIfAuthorized()
    }

    /// The local identifiers of the videos in Photos that are in the album.
    func identifiers(inAlbum id: String) -> Set<String> {
        albumMembers[id] ?? []
    }

    /// The titles of the user albums the asset is in. Callable from any actor: it reads only
    /// PhotoKit, which is thread-safe, and none of this object's state. One small fetch.
    nonisolated func albumTitles(for asset: PHAsset) -> [String] {
        let collections = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
        var titles: Set<String> = []
        for index in 0..<collections.count {
            let collection = collections.object(at: index)
            guard collection.assetCollectionSubtype == .albumRegular, let title = collection.localizedTitle else {
                continue
            }
            titles.insert(title)
        }
        return titles.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Fetching before access is settled would raise the system prompt on its own, and limited
    /// access would raise the picker, so nothing is fetched until access is full.
    private func startIfAuthorized() {
        guard status == .authorized, relay == nil else { return }
        // PhotoKit calls observers on a background queue. The main queue keeps the changes in
        // order, which `changeDetails(for:)` depends on.
        let relay = ChangeRelay { [weak self] change in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.apply(change)
                }
            }
        }
        self.relay = relay
        PHPhotoLibrary.shared().register(relay)

        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result = PHAsset.fetchAssets(with: .video, options: options)
        fetchResult = result
        videos = Self.assets(in: result)
        reloadAlbums()
    }

    private func apply(_ change: PHChange) {
        // Album edits do not show in the video fetch's change details, so any change reloads them.
        reloadAlbums()
        guard let current = fetchResult, let details = change.changeDetails(for: current) else { return }
        let updated = details.fetchResultAfterChanges
        fetchResult = updated
        videos = Self.assets(in: updated)
    }

    /// Changes come in bursts (an iCloud sync, a batch delete), so they are gathered for a moment
    /// before each pass after the first, and one arriving during a pass runs another afterwards
    /// rather than in parallel.
    private func reloadAlbums() {
        albumsStale = true
        guard albumsReload == nil else { return }
        albumsReload = Task { [weak self] in
            guard let self else { return }
            if albumsLoaded {
                try? await Task.sleep(for: .milliseconds(300))
            }
            while albumsStale {
                albumsStale = false
                let found = await Task.detached(priority: .utility) {
                    PhotoLibrary.readAlbums()
                }.value
                // Members first: subscribers to `albums` hear of it before the value is stored and
                // read the members straight away.
                if found.albums != albums || found.members != albumMembers {
                    albumMembers = found.members
                    albums = found.albums
                }
                if !albumsLoaded {
                    albumsLoaded = true
                }
                if albumsStale {
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            albumsReload = nil
        }
    }

    /// One fetch per album; PhotoKit answers the counts and identifiers from its database.
    private nonisolated static func readAlbums() -> (albums: [AlbumRef], members: [String: Set<String>]) {
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        let videosOnly = PHFetchOptions()
        videosOnly.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        var albums: [AlbumRef] = []
        var members: [String: Set<String>] = [:]
        for index in 0..<collections.count {
            let collection = collections.object(at: index)
            let videos = PHAsset.fetchAssets(in: collection, options: videosOnly)
            var identifiers = Set<String>(minimumCapacity: videos.count)
            for position in 0..<videos.count {
                identifiers.insert(videos.object(at: position).localIdentifier)
            }
            let id = collection.localIdentifier
            albums.append(AlbumRef(id: id, title: collection.localizedTitle ?? "Untitled",
                                   videoCount: videos.count))
            members[id] = identifiers
        }
        albums.sort {
            switch $0.title.localizedStandardCompare($1.title) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return $0.id < $1.id
            }
        }
        return (albums, members)
    }

    private static func assets(in result: PHFetchResult<PHAsset>) -> [PHAsset] {
        result.objects(at: IndexSet(integersIn: 0..<result.count))
    }
}

private final class ChangeRelay: NSObject, PHPhotoLibraryChangeObserver {
    private let handler: @Sendable (PHChange) -> Void

    init(_ handler: @escaping @Sendable (PHChange) -> Void) {
        self.handler = handler
        super.init()
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        handler(changeInstance)
    }
}
