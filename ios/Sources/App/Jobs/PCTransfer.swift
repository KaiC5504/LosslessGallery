import Foundation
import Photos
import GalleryCore

enum PCTransferError: LocalizedError {
    case noResource
    case unknownSize
    case unsupportedFile(String)
    case sizeChanged(expected: Int64, read: Int64)
    case helperCopyDiffers
    case helperOutOfStep

    var errorDescription: String? {
        switch self {
        case .noResource:
            return "Photos has no original file for this video."
        case .unknownSize:
            return "Photos did not say how big this video is, so it was not sent."
        case .unsupportedFile(let name):
            return "\(name) is not a .mov, .mp4 or .m4v file, so the PC cannot take it."
        case .sizeChanged(let expected, let read):
            return "Photos handed over \(read) bytes of a \(expected)-byte video, so the upload was stopped."
        case .helperCopyDiffers:
            return "The PC's copy of this video did not match the original twice, so the upload was stopped."
        case .helperOutOfStep:
            return "The PC and this iPhone kept disagreeing about how much was sent, so the upload was stopped."
        }
    }
}

/// Sends an original to the helper. No networking of its own: everything goes through HelperClient.
enum PCTransfer {
    static let chunkSize = 4 << 20
    private static let retryDelays: [UInt64] = [2, 4, 8, 15, 30]
    private static let allowedExtensions: Set<String> = ["mov", "mp4", "m4v"]

    /// Creates the job (or finds out how much the helper already has), then reads the original
    /// from the start, hashing every byte and sending only what the helper lacks. `progress`
    /// reports bytes the helper has confirmed. Returns the hash and size of the whole original,
    /// which the helper has then accepted.
    static func upload(asset: PHAsset, role: RenditionRole, job: Job, client: HelperClient,
                       progress: @escaping (Int64, Int64) -> Void) async throws -> (sha256: String, size: Int64) {
        guard let resource = OriginalReader.resource(for: asset, role: role) else {
            throw PCTransferError.noResource
        }
        guard let total = OriginalReader.fileSize(of: resource), total > 0 else {
            throw PCTransferError.unknownSize
        }
        let filename = resource.originalFilename
        guard allowedExtensions.contains((filename as NSString).pathExtension.lowercased()) else {
            throw PCTransferError.unsupportedFile(filename)
        }

        var hashRetried = false
        var rewinds = 0
        while true {
            let offset = try await withRetries {
                try await client.createJob(id: job.id, filename: filename, size: total, preset: job.preset)
            }
            progress(min(offset, total), total)
            let pass: Pass
            do {
                pass = try await send(resource: resource, total: total, from: offset, jobID: job.id,
                                      client: client, progress: progress)
            } catch Rewind.needed {
                // The helper holds less than was already streamed past; only a fresh read can go back.
                rewinds += 1
                guard rewinds <= 3 else { throw PCTransferError.helperOutOfStep }
                continue
            }
            do {
                try await withRetries {
                    try await client.completeUpload(jobID: job.id, sha256: pass.sha256)
                }
                return (pass.sha256, total)
            } catch HelperError.conflict(let received) where received == 0 {
                // The helper's copy did not match and was dropped.
                guard !hashRetried else { throw PCTransferError.helperCopyDiffers }
                hashRetried = true
            } catch HelperError.conflict {
                rewinds += 1
                guard rewinds <= 3 else { throw PCTransferError.helperOutOfStep }
            }
        }
    }

    private struct Pass {
        var sha256: String
    }

    private enum Rewind: Error {
        case needed
    }

    /// One read of the original. Pieces arrive aligned to `chunkSize`; a resync may leave the
    /// helper's offset anywhere, so each piece is sent from wherever the helper stands within it.
    private static func send(resource: PHAssetResource, total: Int64, from start: Int64, jobID: UUID,
                             client: HelperClient,
                             progress: @escaping (Int64, Int64) -> Void) async throws -> Pass {
        var hasher = SHA256Stream()
        var offset = start
        var read: Int64 = 0
        for try await piece in OriginalReader.chunks(of: resource, chunkSize: chunkSize) {
            try Task.checkCancellation()
            hasher.update(piece)
            let pieceStart = read
            read += Int64(piece.count)
            guard read <= total else { throw PCTransferError.sizeChanged(expected: total, read: read) }

            while let range = UploadPlan.nextRange(received: offset, total: read, chunkSize: Int64(chunkSize)) {
                guard range.lowerBound >= pieceStart else { throw Rewind.needed }
                let lower = piece.startIndex + Int(range.lowerBound - pieceStart)
                let upper = piece.startIndex + Int(range.upperBound - pieceStart)
                let chunk = piece.subdata(in: lower..<upper)
                do {
                    offset = try await withRetries {
                        try await client.upload(chunk, jobID: jobID, offset: range.lowerBound)
                    }
                } catch HelperError.conflict(let received) {
                    // Refused at the offset it says it is at: sending again would loop forever.
                    guard received != range.lowerBound else { throw PCTransferError.helperOutOfStep }
                    offset = received
                }
                progress(min(offset, total), total)
            }
        }
        try Task.checkCancellation()
        guard read == total else { throw PCTransferError.sizeChanged(expected: total, read: read) }
        if offset < total {
            // The helper confirmed less than was sent and the read is over.
            throw Rewind.needed
        }
        return Pass(sha256: hasher.finalizeHex())
    }

    /// Retries only when the PC could not be reached; every answer it gives is final here.
    private static func withRetries<T>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await operation()
            } catch let error as HelperError where error.isTransient && attempt < retryDelays.count {
                try await Task.sleep(nanoseconds: retryDelays[attempt] * 1_000_000_000)
                attempt += 1
            }
        }
    }
}
