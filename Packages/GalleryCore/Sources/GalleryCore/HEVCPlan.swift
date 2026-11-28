import Foundation

public enum HEVCPlan {
    static let floorBitsPerSecond = 1_000_000

    /// A source with no usable bitrate (zero duration, say) gets the floor too.
    public static func targetBitrate(sourceBitsPerSecond: Double, fraction: Double) -> Int {
        let target = (sourceBitsPerSecond * fraction).rounded(.down)
        guard target.isFinite, target > Double(floorBitsPerSecond) else { return floorBitsPerSecond }
        return Int(min(target, 1e15))
    }
}
