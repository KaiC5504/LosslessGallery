import Combine
import Foundation
import Photos

@MainActor
final class PhotoLibrary: ObservableObject {
    @Published private(set) var status: PHAuthorizationStatus
    /// Newest first.
    @Published private(set) var videos: [PHAsset] = []

    private var fetchResult: PHFetchResult<PHAsset>?
    private var relay: ChangeRelay?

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
    }

    private func apply(_ change: PHChange) {
        guard let current = fetchResult, let details = change.changeDetails(for: current) else { return }
        let updated = details.fetchResultAfterChanges
        fetchResult = updated
        videos = Self.assets(in: updated)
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
