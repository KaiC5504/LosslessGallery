import Foundation

public enum TrashPolicy {
    public static let keepDays = 30

    public static func removalDate(trashedAt: Date) -> Date {
        trashedAt.addingTimeInterval(TimeInterval(keepDays) * 86_400)
    }

    public static func isExpired(trashedAt: Date, now: Date) -> Bool {
        now >= removalDate(trashedAt: trashedAt)
    }
}
