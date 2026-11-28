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
            return "The PC's copy of this video does not match the original, so the upload was stopped."
        case .helperOutOfStep:
            return "The PC's answers about how much of the video it holds did not add up, so the upload was stopped."
        }
    }
}

/// Sends an original to the helper. No networking of its own: everything goes through HelperClient,
/// and the offset bookkeeping is GalleryCore's `ResumableUpload`.
enum PCTransfer {
    static let chunkSize = 4 << 20
    private static let allowedExtensions: Set<String> = ["mov", "mp4", "m4v"]

    /// Creates the job (or finds out how much the helper already has), then reads the original
    /// from the start, hashing every byte and sending only what the helper lacks. `progress`
    /// reports bytes the helper has confirmed. Returns the hash and size of the whole original,
    /// which the helper has then accepted. The capture date and `albums` go with the job so the
    /// PC can file its backup of the original.
    static func upload(asset: PHAsset, role: RenditionRole, job: Job, client: HelperClient,
                       progress: @escaping (Int64, Int64) -> Void,
                       albums: [String]? = nil) async throws -> (sha256: String, size: Int64) {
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
        let captureDate = asset.creationDate

        let upload = ResumableUpload(
            total: total, chunkSize: chunkSize,
            read: { OriginalReader.chunks(of: resource, chunkSize: chunkSize) },
            create: {
                try await client.createJob(id: job.id, filename: filename, size: total, preset: job.preset,
                                           captureDate: captureDate, albums: albums)
            },
            put: { chunk, offset in try await client.upload(chunk, jobID: job.id, offset: offset) },
            complete: { sha256 in try await client.completeUpload(jobID: job.id, sha256: sha256) },
            progress: progress)
        do {
            return (try await upload.run(), total)
        } catch let failure as UploadFailure {
            switch failure {
            case .sizeChanged(let expected, let read):
                throw PCTransferError.sizeChanged(expected: expected, read: read)
            case .helperCopyDiffers:
                throw PCTransferError.helperCopyDiffers
            case .helperOutOfStep:
                throw PCTransferError.helperOutOfStep
            }
        }
    }
}
