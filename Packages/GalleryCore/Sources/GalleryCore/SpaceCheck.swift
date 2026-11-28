import Foundation

public enum SpaceCheck {
    /// The reserve keeps the phone usable after the result lands.
    public static func canFit(resultBytes: Int64, freeBytes: Int64, reserve: Int64 = 200 << 20) -> Bool {
        freeBytes >= reserve && freeBytes - reserve >= resultBytes
    }
}
