import Foundation

public enum SpaceCheck {
    /// The reserve keeps the phone usable after the result lands.
    public static func canFit(resultBytes: Int64, freeBytes: Int64, reserve: Int64 = 200 << 20) -> Bool {
        freeBytes >= reserve && freeBytes - reserve >= resultBytes
    }

    /// Room to ask for before the phone's HEVC encoder starts. It aims at half the source's video
    /// bitrate, so half the original is enough; the reserve covers audio and the bitrate floor.
    public static func phoneResultEstimate(originalBytes: Int64) -> Int64 {
        guard originalBytes > 0 else { return 0 }
        return originalBytes / 2 + originalBytes % 2
    }

    /// 1 TiB: more than any iPhone holds, and far below where adding the reserve could overflow.
    public static let largestResult: Int64 = 1 << 40

    /// A result size from the helper that a download can be planned around, or nil. A negative,
    /// empty or absurd size is no real file, and must not reach size arithmetic.
    public static func plausibleResultSize(_ size: Int64?) -> Int64? {
        guard let size, size > 0, size <= largestResult else { return nil }
        return size
    }
}
