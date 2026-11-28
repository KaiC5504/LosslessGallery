import Foundation

public enum StagedWrite {
    /// Streams `chunks` to `url`, hashing as it goes. A partial file is never left behind: if the
    /// stream fails or the task is cancelled, the file is deleted before the error is rethrown.
    public static func write(
        chunks: AsyncThrowingStream<Data, Error>,
        to url: URL
    ) async throws -> (size: Int64, sha256: String) {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url.deletingLastPathComponent(),
                                        withIntermediateDirectories: true)
        guard fileManager.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = try FileHandle(forWritingTo: url)
        var hasher = SHA256Stream()
        var size: Int64 = 0
        do {
            for try await chunk in chunks {
                try handle.write(contentsOf: chunk)
                hasher.update(chunk)
                size += Int64(chunk.count)
            }
            // Cancelling the consumer ends the stream quietly, which would pass for a complete
            // file.
            try Task.checkCancellation()
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? fileManager.removeItem(at: url)
            throw error
        }
        return (size, hasher.finalizeHex())
    }
}
