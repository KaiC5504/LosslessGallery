import Foundation

public enum ResultDownloadError: Error, Equatable, Sendable {
    case notEnoughSpace(needed: Int64, available: Int64)
}

extension ResultDownloadError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notEnoughSpace(let needed, let available):
            let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            return "Not enough free space for the converted video: it needs \(format(needed)) plus "
                + "\(format(200 << 20)) to spare, and \(format(available)) is free."
        }
    }
}

/// The decisions of a resumable result download, apart from the file and the network.
public enum ResultDownload {
    public enum BodyUse: Equatable, Sendable {
        case append
        /// The helper sent the whole file, so what is on disk is replaced.
        case replace
    }

    /// The bytes kept from an earlier attempt: no more than asked for, than are on disk, or than
    /// the result has (a longer file is not this result and starts again).
    public static func resumeOffset(resumeFrom: Int64, onDisk: Int64, expectedSize: Int64) -> Int64 {
        let kept = min(max(resumeFrom, 0), max(onDisk, 0))
        return kept > expectedSize ? 0 : kept
    }

    /// How a reply's body is written; nil for a status that carries no part of the file. A 206
    /// must be exactly the rest of this result, otherwise `HelperError.badRange`.
    public static func bodyUse(status: Int, contentRange: String?, start: Int64,
                               expectedSize: Int64) throws -> BodyUse? {
        switch status {
        case 206:
            guard let range = HelperAPI.contentRange(contentRange), range.first == start,
                  range.last == expectedSize - 1, range.total == expectedSize else {
                throw HelperError.badRange
            }
            return .append
        case 200:
            return .replace
        default:
            return nil
        }
    }

    /// Whether `count` more bytes still fit in a result of `expectedSize`.
    public static func fits(written: Int64, adding count: Int, expectedSize: Int64) -> Bool {
        count >= 0 && written >= 0 && written <= expectedSize && Int64(count) <= expectedSize - written
    }

    /// The rest of the result plus the phone's reserve must be free. Unknown free space is not
    /// held against the download.
    public static func spaceProblem(position: Int64, expectedSize: Int64, freeBytes: Int64?) -> ResultDownloadError? {
        guard let freeBytes else { return nil }
        let needed = max(expectedSize - position, 0)
        return SpaceCheck.canFit(resultBytes: needed, freeBytes: freeBytes)
            ? nil : .notEnoughSpace(needed: needed, available: freeBytes)
    }

    /// A partial file is kept only when the same download can simply be tried again.
    public static func keepsPartialFile(after error: Error) -> Bool {
        if error is CancellationError || error is ResultDownloadError { return true }
        return (error as? HelperError) == .unreachable
    }
}
