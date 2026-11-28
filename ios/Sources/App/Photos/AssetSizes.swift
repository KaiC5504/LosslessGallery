import Foundation
import Photos
import GalleryCore

/// File sizes of originals in Photos. Each lookup asks PhotoKit for the asset's resources, which
/// takes a few milliseconds, so lookups run off the main actor, a few at a time, and are kept
/// until the asset changes.
actor AssetSizes {
    private struct Known {
        let modified: Date?
        let bytes: Int64?
    }

    private static let concurrentLookups = 4

    private var known: [String: Known] = [:]
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Nil when Photos has no original resource or does not report its size.
    func size(of asset: PHAsset) async -> Int64? {
        let id = asset.localIdentifier
        let modified = asset.modificationDate
        if let hit = known[id], hit.modified == modified {
            return hit.bytes
        }
        await acquire()
        defer { release() }
        // Another caller may have read it while this one waited for a slot.
        if let hit = known[id], hit.modified == modified {
            return hit.bytes
        }
        let target = SendableAsset(asset: asset)
        // Detached so the actor stays free to answer cached sizes during the lookup.
        let bytes = await Task.detached(priority: .utility) { () -> Int64? in
            guard let resource = OriginalReader.resource(for: target.asset, role: .original) else { return nil }
            return OriginalReader.fileSize(of: resource)
        }.value
        known[id] = Known(modified: modified, bytes: bytes)
        return bytes
    }

    private func acquire() async {
        if running < Self.concurrentLookups {
            running += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiting.append(continuation)
        }
    }

    /// Hands the slot straight to the next waiter, so `running` only drops when nobody waits.
    private func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}

// PhotoKit model objects are immutable snapshots, so handing them between threads is safe.
struct SendableAsset: @unchecked Sendable {
    let asset: PHAsset
}
