import AVFoundation
import Combine
import Photos
import SwiftUI
import UIKit
import GalleryCore

struct PageSlot: Equatable {
    /// -1, 0 or 1 from the page on screen.
    let offset: Int
    let page: PagePlayer

    static func == (lhs: PageSlot, rhs: PageSlot) -> Bool {
        lhs.offset == rhs.offset && lhs.page === rhs.page
    }
}

struct CompareTarget: Identifiable {
    let asset: PHAsset
    let rendition: Rendition
    let master: URL

    var id: String { asset.localIdentifier }
}

struct ConvertTarget: Identifiable {
    let asset: PHAsset

    var id: String { asset.localIdentifier }
}

/// Names the item it was opened for, so confirming trashes that item even if the viewer has
/// moved on in the meantime.
struct TrashPrompt {
    let entryID: LibraryEntry.ID
    let itemID: UUID
    let message: String
}

/// The viewer's pages and their players. Only the page on screen plays. The neighbour in the
/// direction of travel keeps a loaded, paused player so a swipe shows its picture at once; the
/// other shows its poster, so no more than two videos are decoded at a time, which is all this
/// phone manages with 4K. Pages further away are released.
@MainActor
final class ViewerModel: ObservableObject {
    struct Services {
        let vault: VaultWriter
        let thumbnails: ThumbnailProvider
        let photos: PhotoLibrary
    }

    private static let mutedKey = "viewer.muted"
    /// Photos returns the whole frame scaled to cover this, which is sharp enough to stand in
    /// for the video until it loads.
    private static let posterPixelSize = CGSize(width: 1200, height: 1200)

    @Published private(set) var entries: [LibraryEntry]
    @Published private(set) var index: Int
    @Published private(set) var controlsVisible = false
    @Published private(set) var isMuted: Bool
    @Published private(set) var speed: Double = 1
    @Published private(set) var loops = false
    @Published private(set) var isFastForwarding = false
    @Published private(set) var dismissProgress: CGFloat = 0
    /// Items with a favourite or trash write still on its way to the vault.
    @Published private(set) var pendingWrites: Set<UUID> = []
    @Published var showingInfo = false
    @Published var problem: String?

    let library: LibraryModel
    let services: Services
    let pictureInPicture = PictureInPictureHost()
    var onClose: (() -> Void)?
    /// Set by `close()`, so a disappearance can tell closing from being covered by Compare.
    private(set) var isClosing = false

    private var pages: [LibraryEntry.ID: PagePlayer] = [:]
    private var lead = 1
    private var browsing = false
    private var suspended = false
    private var started = false
    /// Only the first appearance plays; coming back from Compare or a sheet stays paused.
    private var autoplayOnStart = true
    private var subscription: AnyCancellable?

    init(entries: [LibraryEntry], start: LibraryEntry.ID, library: LibraryModel, services: Services) {
        self.entries = entries
        index = entries.firstIndex { $0.id == start } ?? 0
        self.library = library
        self.services = services
        isMuted = UserDefaults.standard.bool(forKey: Self.mutedKey)
    }

    var current: LibraryEntry? {
        entries.indices.contains(index) ? entries[index] : nil
    }

    var currentPage: PagePlayer? {
        current.flatMap { pages[$0.id] }
    }

    var window: [PageSlot] {
        (-1...1).compactMap { offset in
            let position = index + offset
            guard entries.indices.contains(position), let page = pages[entries[position].id] else { return nil }
            return PageSlot(offset: offset, page: page)
        }
    }

    var isConverted: Bool {
        if case .converted? = current { return true }
        return false
    }

    var favoriteState: Bool? {
        guard case .converted(let sidecar, _)? = current else { return nil }
        return sidecar.isFavorite
    }

    /// True while the item on screen has a write in flight, which disables favourite and trash.
    var currentIsPending: Bool {
        guard case .converted(let sidecar, _)? = current else { return false }
        return pendingWrites.contains(sidecar.itemID)
    }

    var shareURL: URL? {
        guard case .converted(let sidecar, _)? = current, let master = library.playableMaster(of: sidecar) else {
            return nil
        }
        return master.url
    }

    var convertAsset: PHAsset? {
        guard case .inPhotos(let photo)? = current else { return nil }
        return library.asset(localIdentifier: photo.localIdentifier)
    }

    /// Only while the original is still in Photos, and not for a copy stored untouched: the same
    /// bytes have nothing to compare.
    var compareTarget: CompareTarget? {
        guard case .converted(let sidecar, true)? = current,
              let identifier = sidecar.photosLocalIdentifier,
              let asset = library.asset(localIdentifier: identifier),
              let master = library.playableMaster(of: sidecar),
              master.rendition.masterSHA256 != master.rendition.originalSHA256
        else { return nil }
        return CompareTarget(asset: asset, rendition: master.rendition, master: master.url)
    }

    /// Says only what is known: "not in Photos" can also mean limited access or a library that
    /// has not loaded yet, so it is not called the only copy.
    func trashPrompt(now: Date = Date()) -> TrashPrompt? {
        guard let entry = current, case .converted(let sidecar, let originalStillInPhotos) = entry,
              !pendingWrites.contains(sidecar.itemID)
        else { return nil }
        let removal = TrashPolicy.removalDate(trashedAt: now).formatted(date: .long, time: .omitted)
        var original: String
        if originalStillInPhotos {
            original = "The original is still in Photos and stays there."
        } else {
            original = "The original isn't in Photos on this iPhone."
            let backups = sidecar.renditions.map(\.originalBackup)
            if !backups.isEmpty, backups.allSatisfy({ $0 != nil }) {
                let computers = Set(backups.compactMap { $0?.pcName }).sorted().joined(separator: ", ")
                original += " A copy of the original is backed up on \(computers)."
            }
        }
        return TrashPrompt(entryID: entry.id, itemID: sidecar.itemID,
                           message: "It moves to Recently Deleted and is removed for good on \(removal). \(original)")
    }

    /// Also called again when the viewer reappears after Compare covered it.
    func start() {
        guard !started else { return }
        started = true
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
        // Not dropping the first value: after Compare it carries whatever changed meanwhile.
        subscription = library.$entries.sink { [weak self] latest in
            self?.refresh(from: latest)
        }
        let play = autoplayOnStart && !suspended
        if !suspended {
            autoplayOnStart = false
        }
        syncWindow(play: play)
    }

    /// For a disappearance while something is presented over the viewer: frees the decoders
    /// but leaves the audio session to whatever is on screen now.
    func releasePages() {
        guard started else { return }
        started = false
        subscription = nil
        pictureInPicture.bind(to: nil)
        for page in pages.values {
            page.release()
        }
        objectWillChange.send()
        pages = [:]
        isFastForwarding = false
    }

    /// The viewer is gone for good.
    func stop() {
        releasePages()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func close() {
        isClosing = true
        pictureInPicture.stop()
        pause()
        onClose?()
    }

    func sceneDidChange(_ phase: ScenePhase) {
        guard phase == .background else { return }
        if pictureInPicture.isActive {
            currentPage?.storeResume()
        } else {
            pause()
        }
    }

    func go(to newIndex: Int) {
        guard entries.indices.contains(newIndex), newIndex != index else { return }
        lead = newIndex > index ? 1 : -1
        pictureInPicture.stop()
        currentPage?.pause()
        isFastForwarding = false
        index = newIndex
        syncWindow(play: !browsing)
    }

    /// A sideways drag has started toward this side, so that neighbour gets the loaded player.
    func willPage(toward direction: Int) {
        guard direction != lead, !browsing else { return }
        lead = direction
        syncWindow(play: false)
    }

    /// While the strip is dragged pages fly past, so they show posters and nothing is decoded.
    func beginBrowsing() {
        guard !browsing else { return }
        browsing = true
        pictureInPicture.stop()
        currentPage?.pause()
        syncWindow(play: false)
    }

    func endBrowsing() {
        guard browsing else { return }
        browsing = false
        syncWindow(play: true)
    }

    func toggleControls() {
        controlsVisible.toggle()
    }

    func setControls(_ visible: Bool) {
        controlsVisible = visible
    }

    func setDismissProgress(_ progress: CGFloat) {
        dismissProgress = progress
    }

    /// Playing goes full screen, as in Photos.
    func togglePlayback() {
        guard let page = currentPage else { return }
        if page.isPlaying {
            page.pause()
        } else {
            if case .failed = page.status { return }
            page.play()
            controlsVisible = false
        }
    }

    func pause() {
        currentPage?.pause()
        isFastForwarding = false
    }

    @discardableResult
    func skip(by seconds: Double) -> Bool {
        guard let page = currentPage, page.status == .ready else { return false }
        page.seek(to: page.time + seconds)
        return true
    }

    func stepFrame(by count: Int) {
        currentPage?.step(by: count)
    }

    func beginFastPlayback() {
        guard let page = currentPage, page.status == .ready else { return }
        page.beginFast()
        isFastForwarding = true
    }

    func endFastPlayback() {
        guard isFastForwarding else { return }
        currentPage?.endFast()
        isFastForwarding = false
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        UserDefaults.standard.set(muted, forKey: Self.mutedKey)
        for page in pages.values {
            page.isMuted = muted
        }
    }

    func setSpeed(_ value: Double) {
        speed = value
        for page in pages.values {
            page.speed = value
        }
    }

    func setLoops(_ value: Bool) {
        loops = value
        for page in pages.values {
            page.loops = value
        }
    }

    func startPictureInPicture() {
        guard let page = currentPage, page.status == .ready else { return }
        page.play()
        pictureInPicture.start()
    }

    /// One write per item at a time: a second tap while the first is on its way is ignored, so
    /// writes cannot land out of order and a failed one's rollback cannot undo a later one.
    func toggleFavorite() {
        guard let entry = current, case .converted(let sidecar, _) = entry,
              !pendingWrites.contains(sidecar.itemID)
        else { return }
        let favorite = !sidecar.isFavorite
        let itemID = sidecar.itemID
        let vault = services.vault
        pendingWrites.insert(itemID)
        setFavorite(favorite, entryID: entry.id)
        Task {
            defer { pendingWrites.remove(itemID) }
            do {
                try await Self.offMain { try vault.setFavorite(itemID: itemID, favorite) }
            } catch {
                setFavorite(!favorite, entryID: entry.id)
                problem = "The favourite could not be saved. \(error.localizedDescription)"
            }
        }
    }

    func trash(_ prompt: TrashPrompt) {
        guard !pendingWrites.contains(prompt.itemID),
              entries.contains(where: { $0.id == prompt.entryID })
        else { return }
        let itemID = prompt.itemID
        let vault = services.vault
        let now = Date()
        pendingWrites.insert(itemID)
        Task {
            defer { pendingWrites.remove(itemID) }
            do {
                try await Self.offMain { try vault.trash(itemID: itemID, at: now) }
                remove(entryID: prompt.entryID)
            } catch {
                problem = "The video could not be moved to Recently Deleted. \(error.localizedDescription)"
            }
        }
    }

    func beginCompare() {
        pictureInPicture.stop()
        currentPage?.pause()
        suspended = true
        for page in pages.values {
            page.detach()
        }
    }

    /// Comes back paused whichever of this and the reappearance runs first.
    func endCompare() {
        suspended = false
        controlsVisible = true
        syncWindow(play: false)
    }

    /// The writer can wait behind a conversion that holds its lock while hashing a large file.
    private nonisolated static func offMain(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await Task.detached(priority: .userInitiated) {
            try work()
        }.value
    }

    private func setFavorite(_ favorite: Bool, entryID: LibraryEntry.ID) {
        guard let position = entries.firstIndex(where: { $0.id == entryID }),
              case .converted(var sidecar, let originalStillInPhotos) = entries[position]
        else { return }
        sidecar.isFavorite = favorite
        entries[position] = .converted(sidecar, originalStillInPhotos: originalStillInPhotos)
    }

    private func remove(entryID: LibraryEntry.ID) {
        guard let position = entries.firstIndex(where: { $0.id == entryID }) else { return }
        let wasCurrent = position == index
        if wasCurrent {
            pictureInPicture.stop()
            isFastForwarding = false
        }
        pages[entryID]?.release()
        pages[entryID] = nil
        entries.remove(at: position)
        guard !entries.isEmpty else {
            close()
            return
        }
        if position < index {
            index -= 1
        } else if wasCurrent {
            // The next video slides into its place; after the last one, the one before it.
            index = min(position, entries.count - 1)
            lead = 1
        }
        syncWindow(play: wasCurrent && started && !suspended)
    }

    /// The entries were a snapshot; this picks up favourites, albums, originals deleted and
    /// videos converted since, without reordering or dropping anything the owner is paging
    /// through. An item with a write in flight keeps what the viewer already shows.
    private func refresh(from latest: [LibraryEntry]) {
        let byID = Dictionary(latest.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var convertedByPhotosID: [String: LibraryEntry] = [:]
        for entry in latest {
            if case .converted(let sidecar, _) = entry, let identifier = sidecar.photosLocalIdentifier {
                convertedByPhotosID[identifier] = entry
            }
        }
        var ids = Set(entries.map(\.id))
        var updated = entries
        for position in updated.indices {
            let entry = updated[position]
            if case .converted(let sidecar, _) = entry, pendingWrites.contains(sidecar.itemID) {
                continue
            }
            if let fresh = byID[entry.id] {
                updated[position] = fresh
            } else if case .inPhotos(let photo) = entry,
                      let converted = convertedByPhotosID[photo.localIdentifier],
                      !ids.contains(converted.id) {
                // Converted while on screen: its id changes from photos: to vault:, so the page
                // and its player move to the new id and keep playing.
                updated[position] = converted
                ids.insert(converted.id)
                if let page = pages.removeValue(forKey: entry.id) {
                    pages[converted.id] = page
                }
            }
        }
        if updated != entries {
            entries = updated
        }
    }

    private func syncWindow(play: Bool) {
        guard started, let current else { return }
        let wanted = Set(((index - 1)...(index + 1)).filter { entries.indices.contains($0) }.map { entries[$0].id })
        var pagesChanged = false
        for (id, page) in pages where !wanted.contains(id) {
            page.release()
            pages[id] = nil
            pagesChanged = true
        }
        for position in (index - 1)...(index + 1) where entries.indices.contains(position) {
            let entry = entries[position]
            if pages[entry.id] == nil {
                pages[entry.id] = makePage(for: entry)
                pagesChanged = true
            }
        }
        // `pages` is not published, and the surface must see a page that came or went.
        if pagesChanged {
            objectWillChange.send()
        }
        guard !suspended, let currentPage = pages[current.id] else { return }

        let leadPosition = entries.indices.contains(index + lead) ? index + lead : index - lead
        let leadID = entries.indices.contains(leadPosition) ? entries[leadPosition].id : nil
        // Detach before attaching, so the count of loaded players never goes over two.
        for (id, page) in pages where id != current.id {
            page.pause()
            if browsing || id != leadID {
                page.detach()
            }
        }
        if browsing {
            currentPage.detach()
            return
        }
        if let leadID, let page = pages[leadID] {
            page.attach(playing: false)
        }
        currentPage.attach(playing: play)
    }

    private func makePage(for entry: LibraryEntry) -> PagePlayer {
        let page = PagePlayer(id: entry.id, source: source(for: entry), aspect: Self.aspect(of: entry, in: library),
                              duration: entry.durationSeconds)
        page.isMuted = isMuted
        page.speed = speed
        page.loops = loops
        page.onEnded = { [weak self, weak page] in
            guard let self, let page, self.currentPage === page else { return }
            self.isFastForwarding = false
            self.controlsVisible = true
        }
        page.loadPoster(from: services.thumbnails, source: library.thumbnailSource(for: entry),
                        pixelSize: Self.posterPixelSize)
        return page
    }

    private func source(for entry: LibraryEntry) -> PlaybackSource {
        switch entry {
        case .inPhotos(let photo):
            guard let asset = library.asset(localIdentifier: photo.localIdentifier) else {
                return .unavailable("This video is no longer in Photos.")
            }
            return .photos(asset)
        case .converted(let sidecar, _):
            guard let master = library.playableMaster(of: sidecar) else {
                return .unavailable("This item has no playable file in the vault.")
            }
            return .file(master.url)
        }
    }

    /// A first guess for the layout; the video track's own shape replaces it once loaded.
    private static func aspect(of entry: LibraryEntry, in library: LibraryModel) -> CGFloat {
        var width = 0
        var height = 0
        switch entry {
        case .inPhotos(let photo):
            if let asset = library.asset(localIdentifier: photo.localIdentifier) {
                width = asset.pixelWidth
                height = asset.pixelHeight
            }
        case .converted(let sidecar, _):
            if let rendition = sidecar.playableRendition {
                width = rendition.pixelWidth
                height = rendition.pixelHeight
            }
        }
        guard width > 0, height > 0 else { return 9.0 / 16.0 }
        return CGFloat(width) / CGFloat(height)
    }
}
