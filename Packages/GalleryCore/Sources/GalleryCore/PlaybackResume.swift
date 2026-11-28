import Foundation

public enum PlaybackResume {
    public static let speeds: [Double] = [0.25, 0.5, 1, 1.5, 2]

    /// nil unless the video is at least 60 s long and the position is between 5% and 95% of it.
    public static func positionToStore(position: Double, duration: Double) -> Double? {
        guard position.isFinite, duration.isFinite, duration >= 60 else { return nil }
        // Multiplying the position avoids the rounding that 0.05 and 0.95 would bring to the edges.
        guard position * 20 >= duration, position * 20 <= duration * 19 else { return nil }
        return position
    }
}
