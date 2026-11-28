import Foundation

public struct StorageSummary: Equatable, Sendable {
    /// Items with at least one rendition, untouched ones included.
    public var convertedCount: Int
    public var originalBytes: Int64
    public var currentBytes: Int64
    public var savedBytes: Int64
    /// 0 when there are no original bytes.
    public var savedFraction: Double
    public var pendingReclaimBytes: Int64

    public init(
        convertedCount: Int,
        originalBytes: Int64,
        currentBytes: Int64,
        savedBytes: Int64,
        savedFraction: Double,
        pendingReclaimBytes: Int64
    ) {
        self.convertedCount = convertedCount
        self.originalBytes = originalBytes
        self.currentBytes = currentBytes
        self.savedBytes = savedBytes
        self.savedFraction = savedFraction
        self.pendingReclaimBytes = pendingReclaimBytes
    }

    public static func compute(sidecars: [Sidecar], pendingReclaimBytes: Int64) -> StorageSummary {
        var count = 0
        var original: Int64 = 0
        var current: Int64 = 0
        for sidecar in sidecars where !sidecar.renditions.isEmpty {
            count += 1
            for rendition in sidecar.renditions {
                original += rendition.originalSize
                current += rendition.masterSize
            }
        }
        let saved = original - current
        return StorageSummary(
            convertedCount: count,
            originalBytes: original,
            currentBytes: current,
            savedBytes: saved,
            savedFraction: original > 0 ? Double(saved) / Double(original) : 0,
            pendingReclaimBytes: pendingReclaimBytes
        )
    }
}
