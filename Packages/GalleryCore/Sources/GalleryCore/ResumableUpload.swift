import Foundation

public enum UploadFailure: Error, Equatable, Sendable {
    case sizeChanged(expected: Int64, read: Int64)
    /// The helper's copy does not hash to the original, or it already holds a different video.
    case helperCopyDiffers
    /// The helper's replies about its offset do not add up, so going on could loop forever.
    case helperOutOfStep
}

/// One original sent to the helper, which is reached only through the closures, so the offset
/// bookkeeping can be tested without a network or PhotoKit.
public struct ResumableUpload {
    public static let retryDelays: [UInt64] = [2, 4, 8, 15, 30]
    /// Reads from the start that the helper may force by asking for bytes already streamed past.
    public static let maxFreshReads = 3
    /// 409s in a row, within one read, that do not take the helper past the furthest point it
    /// has confirmed. A Wi-Fi drop costs one; only a helper going round in circles costs more.
    public static let maxStalledResyncs = 3

    public var total: Int64
    public var chunkSize: Int
    /// A fresh read of the original from its first byte, in pieces of any size.
    public var read: () -> AsyncThrowingStream<Data, Error>
    /// Creates the job, or finds it again; returns the bytes the helper holds.
    public var create: () async throws -> Int64
    /// Sends bytes at an offset; returns the helper's new offset.
    public var put: (Data, Int64) async throws -> Int64
    public var complete: (String) async throws -> Void
    /// Bytes the helper has confirmed, and the total.
    public var progress: (Int64, Int64) -> Void
    /// Waits this many seconds before a retry.
    public var wait: (UInt64) async throws -> Void

    public init(total: Int64, chunkSize: Int,
                read: @escaping () -> AsyncThrowingStream<Data, Error>,
                create: @escaping () async throws -> Int64,
                put: @escaping (Data, Int64) async throws -> Int64,
                complete: @escaping (String) async throws -> Void,
                progress: @escaping (Int64, Int64) -> Void,
                wait: @escaping (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0 * 1_000_000_000) }) {
        precondition(total > 0 && chunkSize > 0)
        self.total = total
        self.chunkSize = chunkSize
        self.read = read
        self.create = create
        self.put = put
        self.complete = complete
        self.progress = progress
        self.wait = wait
    }

    /// Reads the original from the start on every attempt, hashing every byte and sending only
    /// what the helper lacks. Returns the hash of the whole original once the helper accepted it.
    /// Only `HelperError.unreachable` is retried, after `retryDelays`; other errors are thrown.
    public func run() async throws -> String {
        var hashRetried = false
        var freshReads = 0
        while true {
            let offset = try await retrying(create)
            guard (0...total).contains(offset) else { throw UploadFailure.helperOutOfStep }
            progress(offset, total)
            let sha256: String
            do {
                sha256 = try await pass(from: offset)
            } catch Rewind.needed {
                freshReads += 1
                guard freshReads <= Self.maxFreshReads else { throw UploadFailure.helperOutOfStep }
                continue
            }
            do {
                try await retrying { try await complete(sha256) }
                return sha256
            } catch HelperError.conflict(let received) where received == 0 {
                // The helper's copy did not match and was dropped; one more full send.
                guard !hashRetried else { throw UploadFailure.helperCopyDiffers }
                hashRetried = true
            } catch HelperError.conflict(let received) where received >= total {
                // It already queued this job with another hash: the original changed since.
                throw UploadFailure.helperCopyDiffers
            } catch HelperError.conflict {
                freshReads += 1
                guard freshReads <= Self.maxFreshReads else { throw UploadFailure.helperOutOfStep }
            }
        }
    }

    private enum Rewind: Error {
        case needed
    }

    /// One read. A resync may leave the helper's offset anywhere, so each piece is sent from
    /// wherever the helper stands within it.
    private func pass(from start: Int64) async throws -> String {
        var hasher = SHA256Stream()
        var offset = start
        var furthest = start
        var stalls = 0
        var read: Int64 = 0
        for try await piece in self.read() {
            try Task.checkCancellation()
            hasher.update(piece)
            let pieceStart = read
            read += Int64(piece.count)
            guard read <= total else { throw UploadFailure.sizeChanged(expected: total, read: read) }

            while let range = UploadPlan.nextRange(received: offset, total: read, chunkSize: Int64(chunkSize)) {
                guard range.lowerBound >= pieceStart else { throw Rewind.needed }
                let lower = piece.startIndex + Int(range.lowerBound - pieceStart)
                let upper = piece.startIndex + Int(range.upperBound - pieceStart)
                let chunk = piece.subdata(in: lower..<upper)
                do {
                    let received = try await retrying { try await put(chunk, range.lowerBound) }
                    // Accepting the chunk must move the helper forward, and not past what was sent.
                    guard received > range.lowerBound, received <= range.upperBound else {
                        throw UploadFailure.helperOutOfStep
                    }
                    offset = received
                } catch HelperError.conflict(let received) {
                    guard received != range.lowerBound, (0...total).contains(received) else {
                        throw UploadFailure.helperOutOfStep
                    }
                    if received <= furthest {
                        stalls += 1
                        guard stalls <= Self.maxStalledResyncs else { throw UploadFailure.helperOutOfStep }
                    }
                    offset = received
                }
                if offset > furthest {
                    furthest = offset
                    stalls = 0
                }
                progress(offset, total)
            }
        }
        try Task.checkCancellation()
        guard read == total else { throw UploadFailure.sizeChanged(expected: total, read: read) }
        if offset < total {
            // The helper confirmed less than was sent and the read is over.
            throw Rewind.needed
        }
        return hasher.finalizeHex()
    }

    private func retrying<T>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await operation()
            } catch let error as HelperError where error.isTransient && attempt < Self.retryDelays.count {
                try await wait(Self.retryDelays[attempt])
                attempt += 1
            }
        }
    }
}
