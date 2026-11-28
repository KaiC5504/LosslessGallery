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

    private enum CodingKeys: String, CodingKey {
        case helperVersion, encoders, busy, freeBytes, backupEnabled, backupFreeBytes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        helperVersion = try c.decode(String.self, forKey: .helperVersion)
        encoders = try c.decode([String].self, forKey: .encoders)
        busy = try c.decode(Bool.self, forKey: .busy)
        freeBytes = try c.decodeByteCount(forKey: .freeBytes)
        backupEnabled = try c.decodeIfPresent(Bool.self, forKey: .backupEnabled)
        backupFreeBytes = try c.decodeByteCountIfPresent(forKey: .backupFreeBytes)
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

    /// Exactly `YYYY-MM-DDTHH:MM:SS`, an optional `.fraction` of any length, then `Z` or `+HH:MM` / `-HH:MM`.
    /// Anything else, or a field that is out of range for its place (30 February, hour 24), is nil.
    /// Parsed by hand because ISO8601DateFormatter lets trailing text and some invalid fields through.
    static func date(from text: String) -> Date? {
        let b = Array(text.utf8)
        func digits(_ range: Range<Int>) -> Int? {
            guard range.upperBound <= b.count else { return nil }
            var value = 0
            for i in range {
                guard (0x30...0x39).contains(b[i]) else { return nil }
                value = value * 10 + Int(b[i] - 0x30)
            }
            return value
        }
        func separator(_ i: Int, _ expected: UInt8) -> Bool { i < b.count && b[i] == expected }

        guard separator(4, 0x2D), separator(7, 0x2D), separator(10, 0x54), separator(13, 0x3A), separator(16, 0x3A),
              let year = digits(0..<4), let month = digits(5..<7), let day = digits(8..<10),
              let hour = digits(11..<13), let minute = digits(14..<16), let second = digits(17..<19),
              (1...12).contains(month), day >= 1, day <= daysIn(month: month, year: year),
              hour < 24, minute < 60, second < 60 else { return nil }

        var i = 19
        var fraction = 0.0
        if separator(i, 0x2E) {
            let start = i + 1
            i = start
            while i < b.count, (0x30...0x39).contains(b[i]) { i += 1 }
            guard i > start, let value = Double("0." + String(decoding: b[start..<i], as: UTF8.self)) else { return nil }
            fraction = value
        }

        var offset = 0
        if separator(i, 0x5A) {
            i += 1
        } else if separator(i, 0x2B) || separator(i, 0x2D) {
            guard separator(i + 3, 0x3A), let offsetHour = digits((i + 1)..<(i + 3)),
                  let offsetMinute = digits((i + 4)..<(i + 6)), offsetHour < 24, offsetMinute < 60 else { return nil }
            offset = (offsetHour * 3600 + offsetMinute * 60) * (b[i] == 0x2D ? -1 : 1)
            i += 6
        } else {
            return nil
        }
        guard i == b.count else { return nil }

        let seconds = daysSinceEpoch(year: year, month: month, day: day) * 86_400
            + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSince1970: TimeInterval(seconds) + fraction)
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Days from 1970-01-01 in the proleptic Gregorian calendar.
    private static func daysSinceEpoch(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}

/// How long the helper spent on each stage of a job, in seconds; one entry per full encode or
/// scoring pass.
public struct StageTimings: Codable, Equatable, Sendable {
    public var backupSeconds: Double?
    public var probeSeconds: Double?
    public var encodeSeconds: [Double]
    public var scoreSeconds: [Double]

    public init(backupSeconds: Double?, probeSeconds: Double?, encodeSeconds: [Double], scoreSeconds: [Double]) {
        self.backupSeconds = backupSeconds
        self.probeSeconds = probeSeconds
        self.encodeSeconds = encodeSeconds
        self.scoreSeconds = scoreSeconds
    }

    /// The decoder turns `backup_s` into `backupS`.
    private enum CodingKeys: String, CodingKey {
        case backupSeconds = "backupS", probeSeconds = "probeS", encodeSeconds = "encodeS", scoreSeconds = "scoreS"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        backupSeconds = try c.decodeIfPresent(Double.self, forKey: .backupSeconds)
        probeSeconds = try c.decodeIfPresent(Double.self, forKey: .probeSeconds)
        encodeSeconds = try c.decodeIfPresent([Double].self, forKey: .encodeSeconds) ?? []
        scoreSeconds = try c.decodeIfPresent([Double].self, forKey: .scoreSeconds) ?? []
        let all = [backupSeconds, probeSeconds].compactMap { $0 } + encodeSeconds + scoreSeconds
        guard all.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                                                    debugDescription: "A stage time is not a duration."))
        }
    }

    /// The time the helper spent working on the job; nil when it reported none.
    public var totalSeconds: Double? {
        let all = [backupSeconds, probeSeconds].compactMap { $0 } + encodeSeconds + scoreSeconds
        return all.isEmpty ? nil : all.reduce(0, +)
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
    /// nil from a helper that predates stage times.
    public var timings: StageTimings?

    public var isDone: Bool { state == "done" }
    public var isFinished: Bool { state == "done" || state == "failed" }
    /// The PC cannot convert this video at all, as opposed to failing this time.
    public var isUnsupported: Bool {
        state == "failed" && (errorCode == "unsupported" || (error ?? "").hasPrefix("unsupported:"))
    }

    private enum CodingKeys: String, CodingKey {
        case state, received, progress, resultSize, resultSha256, encoder, quality, metTarget
        case vmafMean, vmafP1, error, backup, errorCode, timings
    }

    private static let encoderLimit = 64

    // The backup and timings blocks are extras: one that cannot be read must not fail the whole status.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decode(String.self, forKey: .state)
        received = try c.decodeByteCount(forKey: .received)
        progress = try c.decode(Double.self, forKey: .progress)
        resultSize = try c.decodeByteCountIfPresent(forKey: .resultSize)
        resultSha256 = try c.decodeIfPresent(String.self, forKey: .resultSha256)
        encoder = try c.decodeIfPresent(String.self, forKey: .encoder).map { String($0.prefix(Self.encoderLimit)) }
        quality = try c.decodeIfPresent(Int.self, forKey: .quality)
        metTarget = try c.decodeIfPresent(Bool.self, forKey: .metTarget)
        vmafMean = try c.decodeIfPresent(Double.self, forKey: .vmafMean)
        vmafP1 = try c.decodeIfPresent(Double.self, forKey: .vmafP1)
        error = try c.decodeIfPresent(String.self, forKey: .error).map(HelperAPI.shortened)
        backup = try? c.decodeIfPresent(BackupInfo.self, forKey: .backup)
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        timings = try? c.decodeIfPresent(StageTimings.self, forKey: .timings)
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

    /// Whether the same pairing code may still work: only a refusal says it is spent or wrong.
    public var allowsPairingRetry: Bool { self != .pairingRefused }

    /// An unreachable PC is explained by `LinkBlock.current` when the link found a reason.
    public func message(pcName: String) -> String {
        message(pcName: pcName, block: LinkBlock.current)
    }

    /// The wording while pairing, where Settings has no PC to forget yet and the scanner is still open.
    public func pairingMessage(pcName: String) -> String {
        pairingMessage(pcName: pcName, block: LinkBlock.current)
    }

    public func pairingMessage(pcName: String, block: LinkBlock?) -> String {
        switch self {
        case .unreachable:
            switch block {
            case .lowDataMode:
                return message(pcName: pcName, block: block)
            case .localNetworkDenied:
                return "Lossless Gallery is not allowed to reach \(pcName) on your local network. If iPhone is "
                    + "asking, tap Allow. Otherwise turn on Lossless Gallery in Settings > Privacy & Security > "
                    + "Local Network. Then tap Try Again."
            case nil:
                return "Can't reach \(pcName). If iPhone asks to find devices on your local network, tap Allow. "
                    + "Otherwise check that Lossless Gallery is on in Settings > Privacy & Security > Local Network, "
                    + "that this iPhone is on the same Wi-Fi as the PC and that the helper is running. "
                    + "Then tap Try Again."
            }
        case .untrusted:
            return "The computer that answered is not the PC that showed this code, so the code was not sent. "
                + "Check that this iPhone is on the same Wi-Fi as the PC, then tap Try Again."
        default:
            return message(pcName: pcName, block: block)
        }
    }

    public func message(pcName: String, block: LinkBlock?) -> String {
        switch self {
        case .unreachable:
            switch block {
            case .lowDataMode:
                return "Can't reach \(pcName) while Low Data Mode is on for this Wi-Fi. Turn it off in "
                    + "Settings > Wi-Fi: tap ⓘ next to the network."
            case .localNetworkDenied:
                return "Can't reach \(pcName) because Lossless Gallery is not allowed on your local network. "
                    + "Turn it on in Settings > Privacy & Security > Local Network."
            case nil:
                return "Can't reach \(pcName). Check that it is on, that the helper is running and that this iPhone "
                    + "is on the same Wi-Fi. If the PC's address changed, tap Forget this PC in Settings, "
                    + "then pair again."
            }
        case .untrusted:
            return "This is not the PC you paired with. If its address changed or you set up the helper again, "
                + "tap Forget this PC in Settings, then pair again."
        case .unauthorized:
            return "\(pcName) no longer knows this iPhone. Tap Forget this PC in Settings, then pair again."
        case .pairingRefused:
            return "That pairing code is wrong, used or expired. Run lgallery-helper pair on the PC to show "
                + "a new one."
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

/// A setting of this iPhone that keeps the link from reaching the PC at all. It belongs to the
/// phone rather than to one request, and every caller already turns `.unreachable` into text, so
/// the link records its latest finding here instead of giving the error a new shape.
public enum LinkBlock: Equatable, Sendable {
    /// The Wi-Fi is in Low Data Mode, which the link never uses.
    case lowDataMode
    /// Lossless Gallery is not allowed under Settings > Privacy & Security > Local Network.
    case localNetworkDenied

    private static let latest = LinkBlockStore()

    /// What the last failed request found; nil after a request that got through or failed for no known reason.
    public static var current: LinkBlock? {
        get { latest.value }
        set { latest.value = newValue }
    }
}

private final class LinkBlockStore: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: LinkBlock?

    var value: LinkBlock? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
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

        private enum CodingKeys: String, CodingKey {
            case received
        }

        public init(from decoder: Decoder) throws {
            received = try decoder.container(keyedBy: CodingKeys.self).decodeByteCount(forKey: .received)
        }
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
            if let received = reply?.received, isByteCount(received) {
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

    static func shortened(_ text: String) -> String {
        let flat = text.components(separatedBy: .newlines).joined(separator: " ")
        return flat.count > 300 ? String(flat.prefix(300)) + "…" : flat
    }

    /// The most bytes any size or offset from the helper may claim (1 PiB). Far above any video or
    /// disk, and far enough below `Int64.max` that sums and differences of such counts cannot overflow.
    public static let maxByteCount: Int64 = 1 << 50

    public static func isByteCount(_ value: Int64) -> Bool {
        (0...maxByteCount).contains(value)
    }
}

extension KeyedDecodingContainer {
    func decodeByteCount(forKey key: Key) throws -> Int64 {
        try checkedByteCount(decode(Int64.self, forKey: key), forKey: key)
    }

    func decodeByteCountIfPresent(forKey key: Key) throws -> Int64? {
        try decodeIfPresent(Int64.self, forKey: key).map { try checkedByteCount($0, forKey: key) }
    }

    private func checkedByteCount(_ value: Int64, forKey key: Key) throws -> Int64 {
        guard HelperAPI.isByteCount(value) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self,
                                                   debugDescription: "Not a byte count: \(value)")
        }
        return value
    }
}
