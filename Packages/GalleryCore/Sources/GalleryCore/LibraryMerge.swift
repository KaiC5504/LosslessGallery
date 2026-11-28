import Foundation

/// What the library needs to know about a video in Photos, without PhotoKit.
public struct PhotoRef: Equatable, Sendable {
    public var localIdentifier: String
    public var captureDate: Date?
    public var durationSeconds: Double

    public init(localIdentifier: String, captureDate: Date?, durationSeconds: Double) {
        self.localIdentifier = localIdentifier
        self.captureDate = captureDate
        self.durationSeconds = durationSeconds
    }
}

public enum LibraryEntry: Equatable, Identifiable, Sendable {
    case inPhotos(PhotoRef)
    case converted(Sidecar, originalStillInPhotos: Bool)

    public var id: String {
        switch self {
        case .inPhotos(let photo): return "photos:\(photo.localIdentifier)"
        case .converted(let sidecar, _): return "vault:\(sidecar.itemID.uuidString)"
        }
    }

    public var captureDate: Date? {
        switch self {
        case .inPhotos(let photo): return photo.captureDate
        case .converted(let sidecar, _): return sidecar.captureDate
        }
    }

    public var durationSeconds: Double {
        switch self {
        case .inPhotos(let photo): return photo.durationSeconds
        case .converted(let sidecar, _): return sidecar.playableRendition?.durationSeconds ?? 0
        }
    }
}

public enum LibraryFilter: CaseIterable, Equatable, Sendable {
    case all, inPhotos, converted
}

public enum LibraryMerge {
    /// Every video once: an asset that is in the vault shows as its vault item. Newest first,
    /// undated last, ties by id so the order never shuffles between updates.
    public static func merge(photos: [PhotoRef], vault: [Sidecar], filter: LibraryFilter) -> [LibraryEntry] {
        let inPhotos = Set(photos.map(\.localIdentifier))
        let claimed = Set(vault.compactMap(\.photosLocalIdentifier))

        var entries: [LibraryEntry] = []
        if filter != .inPhotos {
            entries += vault.map { sidecar in
                let still = sidecar.photosLocalIdentifier.map(inPhotos.contains) ?? false
                return .converted(sidecar, originalStillInPhotos: still)
            }
        }
        if filter != .converted {
            entries += photos.filter { !claimed.contains($0.localIdentifier) }.map(LibraryEntry.inPhotos)
        }
        return entries.sorted(by: isOrderedBefore)
    }

    private static func isOrderedBefore(_ a: LibraryEntry, _ b: LibraryEntry) -> Bool {
        switch (a.captureDate, b.captureDate) {
        case let (x?, y?) where x != y: return x > y
        case (.some, nil): return true
        case (nil, .some): return false
        default: return a.id < b.id
        }
    }
}

extension Sidecar {
    /// What the owner sees: the edit when there is one, as in Photos.
    public var playableRendition: Rendition? {
        renditions.first { $0.role == .edited } ?? renditions.first { $0.role == .original }
    }
}
