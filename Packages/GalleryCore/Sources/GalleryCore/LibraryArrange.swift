import Foundation

public enum LibrarySort: CaseIterable, Sendable {
    case newest, largest
}

public struct AlbumScope: Equatable, Sendable {
    public var title: String
    public var photoIdentifiers: Set<String>

    public init(title: String, photoIdentifiers: Set<String>) {
        self.title = title
        self.photoIdentifiers = photoIdentifiers
    }
}

public enum LibraryArrange {
    /// An entry is in the album when its Photos identifier is a member. A converted video whose
    /// original is gone from Photos has no live identifier to match, so its sidecar's `albums`
    /// containing the title keeps it in the album; while the original exists, Photos decides.
    /// `.largest` sorts by byteSize descending, unknown sizes last, ties by newest.
    public static func arrange(_ entries: [LibraryEntry], sort: LibrarySort, album: AlbumScope?) -> [LibraryEntry] {
        let scoped = album.map { scope in entries.filter { isMember($0, of: scope) } } ?? entries
        switch sort {
        case .newest:
            return scoped.sorted(by: LibraryMerge.isOrderedBefore)
        case .largest:
            return scoped.sorted { a, b in
                switch (a.byteSize, b.byteSize) {
                case let (x?, y?) where x != y: return x > y
                case (.some, nil): return true
                case (nil, .some): return false
                default: return LibraryMerge.isOrderedBefore(a, b)
                }
            }
        }
    }

    private static func isMember(_ entry: LibraryEntry, of scope: AlbumScope) -> Bool {
        switch entry {
        case .inPhotos(let photo):
            return scope.photoIdentifiers.contains(photo.localIdentifier)
        case .converted(let sidecar, let originalStillInPhotos):
            if let identifier = sidecar.photosLocalIdentifier, scope.photoIdentifiers.contains(identifier) {
                return true
            }
            return !originalStillInPhotos && (sidecar.albums?.contains(scope.title) ?? false)
        }
    }
}
