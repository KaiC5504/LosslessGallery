import Foundation

public struct HelperStatus: Codable, Equatable, Sendable {
    public var helperVersion: String
    public var encoders: [String]
    public var busy: Bool
    public var freeBytes: Int64
    /// nil from a helper that predates backups.
    public var backupEnabled: Bool?
    public var backupFreeBytes: Int64?

    public init(helperVersion: String, encoders: [String], busy: Bool, freeBytes: Int64,
                backupEnabled: Bool? = nil, backupFreeBytes: Int64? = nil) {
        self.helperVersion = helperVersion
        self.encoders = encoders
        self.busy = busy
        self.freeBytes = freeBytes
        self.backupEnabled = backupEnabled
        self.backupFreeBytes = backupFreeBytes
    }
}

/// Where the helper stored the original, as reported on a job.
public struct BackupInfo: Codable, Equatable, Sendable {
    /// Inside the backup folder, forward slashes.
    public var relativePath: String
    public var sha256: String
    public var backedUpAt: Date

    public init(relativePath: String, sha256: String, backedUpAt: Date) {
        self.relativePath = relativePath
        self.sha256 = sha256
        self.backedUpAt = backedUpAt
    }

    private enum CodingKeys: String, CodingKey {
        case relativePath, sha256, backedUpAt
    }

    // The helper writes ISO 8601 text and the shared decoder has no date strategy, so the
    // date is read here rather than changing how every other date would decode.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        relativePath = try container.decode(String.self, forKey: .relativePath)
        sha256 = try container.decode(String.self, forKey: .sha256)
        let text = try container.decode(String.self, forKey: .backedUpAt)
        guard let date = WireDate.date(from: text) else {
            throw DecodingError.dataCorruptedError(forKey: .backedUpAt, in: container,
                                                   debugDescription: "Not an ISO 8601 date: \(text)")
        }
        backedUpAt = date
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(relativePath, forKey: .relativePath)
        try container.encode(sha256, forKey: .sha256)
        try container.encode(WireDate.string(from: backedUpAt), forKey: .backedUpAt)
    }
}

/// ISO 8601 text as the helper's Python writes and reads it.
enum WireDate {
    static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// Accepts "Z" or a numeric offset, fractional seconds of any length, and no zone at all (UTC).
    static func date(from text: String) -> Date? {
        var body = text
        var fraction = 0.0
        if let dot = body.firstIndex(of: "."), body[..<dot].contains("T") {
            let digits = String(body[body.index(after: dot)...].prefix { $0.isASCII && $0.isNumber })
            guard !digits.isEmpty, let value = Double("0." + digits) else { return nil }
            fraction = value
            body.removeSubrange(dot..<body.index(dot, offsetBy: digits.count + 1))
        }
        if let timeStart = body.firstIndex(of: "T"),
           !body[timeStart...].contains(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            body += "Z"
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: body).map { $0.addingTimeInterval(fraction) }
    }
}

public struct RemoteJobStatus: Codable, Equatable, Sendable {
    /// receiving, queued, encoding, scoring, done or failed.
    public var state: String
    public var received: Int64
    public var progress: Double
    public var resultSize: Int64?
    public var resultSha256: String?
    public var encoder: String?
    public var quality: Int?
    public var metTarget: Bool?
    public var vmafMean: Double?
    public var vmafP1: Double?
    public var error: String?
    public var backup: BackupInfo?
    /// "restarted", "result_gone", "backup_failed", "unsupported" or "encode_failed"; nil from an older helper.
    public var errorCode: String?

    public var isDone: Bool { state == "done" }
    public var isFinished: Bool { state == "done" || state == "failed" }
    /// The PC cannot convert this video at all, as opposed to failing this time.
    public var isUnsupported: Bool {
        state == "failed" && (errorCode == "unsupported" || (error ?? "").hasPrefix("unsupported:"))
    }
}

public enum UploadPlan {
    public static func nextRange(received: Int64, total: Int64, chunkSize: Int64) -> Range<Int64>? {
        guard chunkSize > 0, received >= 0, received < total else { return nil }
        return received..<min(received + chunkSize, total)
    }
}

public enum HelperError: Error, Equatable, Sendable {
    /// No answer: the PC is off, the helper is stopped, Wi-Fi is down or the request timed out.
    case unreachable
    /// The certificate is not the one the phone paired with.
    case untrusted
    /// The helper no longer knows this phone's token.
    case unauthorized
    /// The pairing code is wrong, used or expired.
    case pairingRefused
    case unknownJob
    /// The helper holds `received` bytes of the upload, not what the phone sent.
    case conflict(received: Int64)
    /// The converted video is not ready to download.
    case notReady
    case pcOutOfSpace
    case badRange
    /// The downloaded file does not match the size or hash the helper reported.
    case resultMismatch
    case server(String)

    public var isTransient: Bool { self == .unreachable }

    public func message(pcName: String) -> String {
        switch self {
        case .unreachable:
            return "Can't reach \(pcName). Check that the helper is running on the same Wi-Fi, or scan its code again."
        case .untrusted:
            return "This is not the PC you paired with. Scan its code again."
        case .unauthorized:
            return "\(pcName) no longer knows this iPhone. Forget this PC in Settings and pair again."
        case .pairingRefused:
            return "That pairing code is wrong, used or expired. Show a new one with `lgallery-helper pair`."
        case .unknownJob:
            return "\(pcName) no longer has this job."
        case .conflict:
            return "\(pcName) holds a different part of the upload than this iPhone sent."
        case .notReady:
            return "\(pcName) has not finished converting this video."
        case .pcOutOfSpace:
            return "\(pcName) is out of disk space."
        case .badRange:
            return "\(pcName) could not resume the download."
        case .resultMismatch:
            return "The converted video from \(pcName) arrived damaged, so it was deleted."
        case .server(let text):
            return "\(pcName) said: \(text)"
        }
    }
}

extension HelperError: LocalizedError {
    public var errorDescription: String? { message(pcName: "the PC") }
}

/// The helper's wire format: snake_case JSON, errors as {"error": "..."}.
public enum HelperAPI {
    public enum Route: CaseIterable, Sendable {
        case pair, status, createJob, upload, complete, jobStatus, result, deleteJob
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }

    public struct PairRequest: Encodable, Sendable {
        public var code: String
        public var deviceName: String

        public init(code: String, deviceName: String) {
            self.code = code
            self.deviceName = deviceName
        }
    }

    public struct PairReply: Decodable, Sendable {
        public var token: String
        public var helperName: String
        public var helperVersion: String
    }

    public struct CreateJobRequest: Encodable, Sendable {
        public var jobId: String
        public var filename: String
        public var size: Int64
        public var preset: String
        public var captureDate: Date?
        public var albums: [String]?

        public init(jobID: UUID, filename: String, size: Int64, preset: String,
                    captureDate: Date? = nil, albums: [String]? = nil) {
            jobId = jobID.uuidString
            self.filename = filename
            self.size = size
            self.preset = preset
            self.captureDate = captureDate
            self.albums = albums
        }

        private enum CodingKeys: String, CodingKey {
            case jobId, filename, size, preset, captureDate, albums
        }

        // The date goes out as ISO 8601 text; the shared encoder would write a bare number.
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(jobId, forKey: .jobId)
            try container.encode(filename, forKey: .filename)
            try container.encode(size, forKey: .size)
            try container.encode(preset, forKey: .preset)
            try container.encodeIfPresent(captureDate.map(WireDate.string(from:)), forKey: .captureDate)
            try container.encodeIfPresent(albums, forKey: .albums)
        }
    }

    public struct ReceivedReply: Decodable, Sendable {
        public var received: Int64
    }

    public struct CompleteRequest: Encodable, Sendable {
        public var sha256: String

        public init(sha256: String) {
            self.sha256 = sha256
        }
    }

    private struct ErrorReply: Decodable {
        var error: String?
        var received: Int64?
    }

    /// Maps a non-success answer. A 409 is an offset only on the upload routes and only when it
    /// carries "received"; elsewhere it means something else and must not move the upload.
    public static func error(for route: Route, status: Int, body: Data) -> HelperError {
        let reply = try? makeDecoder().decode(ErrorReply.self, from: body)
        let text = reply?.error.map(shortened) ?? "The helper answered with status \(status)."
        switch status {
        case 401:
            return .unauthorized
        case 403 where route == .pair:
            return .pairingRefused
        case 404 where [.upload, .complete, .jobStatus, .result, .deleteJob].contains(route):
            return .unknownJob
        case 409 where route == .upload || route == .complete:
            if let received = reply?.received, received >= 0 {
                return .conflict(received: received)
            }
            return .server(text)
        case 409 where route == .result:
            return .notReady
        case 416:
            return .badRange
        case 507:
            return .pcOutOfSpace
        default:
            return .server(text)
        }
    }

    /// The first byte of a "bytes first-last/total" Content-Range.
    public static func contentRangeStart(_ header: String?) -> Int64? {
        guard let header, header.hasPrefix("bytes ") else { return nil }
        let range = header.dropFirst("bytes ".count).prefix { $0 != "/" }
        guard let dash = range.firstIndex(of: "-") else { return nil }
        return Int64(range[..<dash])
    }

    /// All three numbers of a "bytes first-last/total" Content-Range; nil for any other form.
    public static func contentRange(_ header: String?) -> (first: Int64, last: Int64, total: Int64)? {
        guard let header, header.hasPrefix("bytes ") else { return nil }
        let parts = header.dropFirst("bytes ".count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let first = Int64(bounds[0]), let last = Int64(bounds[1]),
              let total = Int64(parts[1]), first >= 0, first <= last, last < total else { return nil }
        return (first, last, total)
    }

    private static func shortened(_ text: String) -> String {
        let flat = text.components(separatedBy: .newlines).joined(separator: " ")
        return flat.count > 300 ? String(flat.prefix(300)) + "…" : flat
    }
}
