import Foundation
import GalleryCore

/// The helper's routes. Every URL is built from the paired endpoint and the app's own paths;
/// nothing the helper answers is ever used as an address.
final class HelperClient: @unchecked Sendable {
    let pairing: Pairing
    private let token: String
    private let session: PinnedSession

    init(pairing: Pairing, token: String) {
        self.pairing = pairing
        self.token = token
        session = PinnedSession(fingerprint: pairing.fingerprint)
    }

    deinit {
        session.invalidate()
    }

    static func pair(_ payload: PairingPayload, deviceName: String) async throws -> (Pairing, token: String) {
        let session = PinnedSession(fingerprint: payload.fingerprint)
        defer { session.invalidate() }
        let trimmed = String(deviceName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        let body = try HelperAPI.makeEncoder().encode(
            HelperAPI.PairRequest(code: payload.code, deviceName: trimmed.isEmpty ? "iPhone" : trimmed))
        let request = try makeRequest(endpoint: payload.endpoint, method: "POST", path: "/v1/pair",
                                      token: nil, json: body)
        let (response, data) = try await session.send(request)
        try check(response, data, route: .pair)
        let reply = try decode(HelperAPI.PairReply.self, from: data)
        guard isUsableToken(reply.token) else {
            throw HelperError.server("The helper sent a token this iPhone cannot use.")
        }
        let helperName = reply.helperName.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairing = Pairing(name: helperName.isEmpty ? payload.name : String(helperName.prefix(128)),
                              endpoint: payload.endpoint, fingerprint: payload.fingerprint)
        return (pairing, token: reply.token)
    }

    func status() async throws -> HelperStatus {
        let data = try await call("GET", "/v1/status", route: .status)
        return try Self.decode(HelperStatus.self, from: data)
    }

    /// Returns how many bytes of the original the helper already holds.
    func createJob(id: UUID, filename: String, size: Int64, preset: String, captureDate: Date? = nil,
                   albums: [String]? = nil) async throws -> Int64 {
        var request = HelperAPI.CreateJobRequest(jobID: id, filename: filename, size: size, preset: preset)
        request.captureDate = captureDate
        request.albums = albums
        let body = try HelperAPI.makeEncoder().encode(request)
        let data = try await call("POST", "/v1/jobs", route: .createJob, json: body)
        return try Self.decode(HelperAPI.ReceivedReply.self, from: data).received
    }

    /// Returns the helper's new offset.
    func upload(_ chunk: Data, jobID: UUID, offset: Int64) async throws -> Int64 {
        var request = try makeRequest("PUT", "/v1/jobs/\(jobID.uuidString)/source", query: "offset=\(offset)")
        request.httpBody = chunk
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (response, data) = try await session.send(request)
        try Self.check(response, data, route: .upload)
        return try Self.decode(HelperAPI.ReceivedReply.self, from: data).received
    }

    func completeUpload(jobID: UUID, sha256: String) async throws {
        let body = try HelperAPI.makeEncoder().encode(HelperAPI.CompleteRequest(sha256: sha256))
        _ = try await call("POST", "/v1/jobs/\(jobID.uuidString)/source/complete", route: .complete, json: body)
    }

    func jobStatus(_ id: UUID) async throws -> RemoteJobStatus {
        let data = try await call("GET", "/v1/jobs/\(id.uuidString)", route: .jobStatus)
        return try Self.decode(RemoteJobStatus.self, from: data)
    }

    /// Appends to what is already at `url` (up to `resumeFrom` bytes are kept), then checks the
    /// whole file against the size and hash the helper reports. Nothing past that size is written.
    /// The partial file is kept only for a failure that a later call can resume from.
    func downloadResult(jobID: UUID, to url: URL, resumeFrom: Int64,
                        progress: @escaping (Int64) -> Void) async throws {
        let status = try await jobStatus(jobID)
        guard status.isDone, let expectedSize = status.resultSize, expectedSize > 0,
              let expectedHash = status.resultSha256?.lowercased() else {
            throw HelperError.notReady
        }
        let fileManager = FileManager.default
        let folder = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        // The staged file may have a second name, the vault's master after a commit, and
        // writing through it would change that file too. A restart unlinks it and starts a new one.
        var position: Int64 = 0
        if let existing = Self.singlyLinkedSize(at: url) {
            position = ResultDownload.resumeOffset(resumeFrom: resumeFrom, onDisk: existing,
                                                   expectedSize: expectedSize)
        }
        if position == 0 {
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
            guard fileManager.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        do {
            // Only a file with no other name gets here with bytes to keep, so cutting it is safe.
            if Int64(try handle.seekToEnd()) > position {
                try handle.truncate(atOffset: UInt64(position))
            }
            try handle.seek(toOffset: UInt64(position))
            let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage
            if let problem = ResultDownload.spaceProblem(position: position, expectedSize: expectedSize,
                                                         freeBytes: free) {
                throw problem
            }
            progress(position)
            while position < expectedSize {
                let before = position
                do {
                    position = try await fetch(jobID, from: position, expectedSize: expectedSize, into: handle,
                                               progress: progress)
                } catch HelperError.unreachable {
                    // The resource timeout ends long downloads; carry on while bytes keep arriving.
                    position = Int64(try handle.offset())
                    guard position > before else { throw HelperError.unreachable }
                }
                if position == before { throw HelperError.unreachable }
            }
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            if !ResultDownload.keepsPartialFile(after: error) {
                try? fileManager.removeItem(at: url)
            }
            throw error
        }

        let size = (try fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        guard size == expectedSize, try SHA256Stream.hashFile(at: url) == expectedHash else {
            try? fileManager.removeItem(at: url)
            throw HelperError.resultMismatch
        }
    }

    func deleteJob(_ id: UUID) async throws {
        _ = try await call("DELETE", "/v1/jobs/\(id.uuidString)", route: .deleteJob)
    }

    private func fetch(_ jobID: UUID, from start: Int64, expectedSize: Int64, into handle: FileHandle,
                       progress: @escaping (Int64) -> Void) async throws -> Int64 {
        var request = try makeRequest("GET", "/v1/jobs/\(jobID.uuidString)/result")
        if start > 0 {
            request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
        }
        request.setValue("video/mp4", forHTTPHeaderField: "Accept")
        let written = Counter(start)
        let (response, data) = try await session.send(request) { response in
            guard let use = try ResultDownload.bodyUse(
                status: response.statusCode, contentRange: response.value(forHTTPHeaderField: "Content-Range"),
                start: start, expectedSize: expectedSize) else { return nil }
            if use == .replace {
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
                written.value = 0
            }
            return { data in
                guard ResultDownload.fits(written: written.value, adding: data.count, expectedSize: expectedSize) else {
                    throw HelperError.resultMismatch
                }
                try handle.write(contentsOf: data)
                written.value += Int64(data.count)
                progress(written.value)
            }
        }
        guard response.statusCode == 200 || response.statusCode == 206 else {
            throw HelperAPI.error(for: .result, status: response.statusCode, body: data)
        }
        return written.value
    }

    private func call(_ method: String, _ path: String, route: HelperAPI.Route, json: Data? = nil) async throws -> Data {
        let request = try makeRequest(method, path, json: json)
        let (response, data) = try await session.send(request)
        try Self.check(response, data, route: route)
        return data
    }

    private func makeRequest(_ method: String, _ path: String, query: String? = nil,
                             json: Data? = nil) throws -> URLRequest {
        try Self.makeRequest(endpoint: pairing.endpoint, method: method, path: path, query: query,
                             token: token, json: json)
    }

    private static func makeRequest(endpoint: LocalEndpoint, method: String, path: String, query: String? = nil,
                                    token: String?, json: Data? = nil) throws -> URLRequest {
        guard let url = endpoint.url(path: path, query: query) else {
            throw HelperError.server("The helper's address could not be used.")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let json {
            request.httpBody = json
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private static func check(_ response: HTTPURLResponse, _ data: Data, route: HelperAPI.Route) throws {
        guard response.statusCode == 200 else {
            throw HelperAPI.error(for: route, status: response.statusCode, body: data)
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try HelperAPI.makeDecoder().decode(type, from: data)
        } catch {
            throw HelperError.server("The helper's answer could not be read.")
        }
    }

    /// The size of the regular file at `url` when nothing else links to it; nil otherwise.
    private static func singlyLinkedSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              (attributes[.referenceCount] as? NSNumber)?.intValue == 1,
              let size = (attributes[.size] as? NSNumber)?.int64Value else { return nil }
        return size
    }

    /// The token goes into a header, so only characters that cannot break one are accepted.
    private static func isUsableToken(_ token: String) -> Bool {
        (16...256).contains(token.utf8.count) && token.unicodeScalars.allSatisfy { scalar in
            ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
                || "-_.~+/=".unicodeScalars.contains(scalar)
        }
    }
}

/// Written on the session's queue while a download runs, read after it ends.
private final class Counter: @unchecked Sendable {
    var value: Int64

    init(_ value: Int64) {
        self.value = value
    }
}
