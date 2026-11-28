import Foundation

public enum HEVCPlan {
    static let floorBitsPerSecond = 1_000_000

    /// A source with no usable bitrate (zero duration, say) gets the floor too.
    public static func targetBitrate(sourceBitsPerSecond: Double, fraction: Double) -> Int {
        let target = (sourceBitsPerSecond * fraction).rounded(.down)
        guard target.isFinite else { return floorBitsPerSecond }
        return max(floorBitsPerSecond, Int(min(target, 1e15)))
    }
}
