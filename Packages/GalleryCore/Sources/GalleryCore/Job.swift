import Foundation

public enum JobRoute: String, Codable, Equatable, Sendable {
    case pcAV1, phoneHEVC
}

public enum JobState: String, Codable, Equatable, Sendable, CaseIterable {
    case queued, uploading, encodingOnPC, downloading, convertingOnPhone, verifying
    case committed, failed, cancelled

    public var isTerminal: Bool {
        switch self {
        case .committed, .failed, .cancelled: return true
        default: return false
        }
    }
}

public enum JobEvent: Codable, Equatable, Sendable {
    case start, uploadFinished, encodeFinished, downloadFinished, conversionFinished
    case verificationPassed
    case verificationFailed(String)
    case error(String)
    case cancel, retry, interrupted
}

public struct Job: Identifiable, Codable, Equatable, Sendable {
    /// Also the helper's job id.
    public var id: UUID
    public var photosLocalIdentifier: String
    public var role: RenditionRole
    public var route: JobRoute
    /// The PC preset, "balanced" or "smaller"; "phone" on the phone route, whose encoder has one setting.
    public var preset: String
    public var state: JobState
    public var bytesDone: Int64
    public var bytesTotal: Int64
    /// Set as soon as the original has been read in full.
    public var originalSHA256: String?
    public var attempts: Int
    public var lastError: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID,
        photosLocalIdentifier: String,
        role: RenditionRole,
        route: JobRoute,
        preset: String,
        state: JobState = .queued,
        bytesDone: Int64 = 0,
        bytesTotal: Int64 = 0,
        originalSHA256: String? = nil,
        attempts: Int = 0,
        lastError: String? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.photosLocalIdentifier = photosLocalIdentifier
        self.role = role
        self.route = route
        self.preset = preset
        self.state = state
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.originalSHA256 = originalSHA256
        self.attempts = attempts
        self.lastError = lastError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum JobTransitionError: Error, Equatable {
    case illegal(from: JobState, event: JobEvent)
}

public enum JobTransition {
    public static func next(from: JobState, route: JobRoute, on: JobEvent) throws -> JobState {
        switch (from, on) {
        case (.queued, .start):
            return route == .pcAV1 ? .uploading : .convertingOnPhone
        case (.uploading, .uploadFinished): return .encodingOnPC
        case (.encodingOnPC, .encodeFinished): return .downloading
        case (.downloading, .downloadFinished): return .verifying
        case (.convertingOnPhone, .conversionFinished): return .verifying
        case (.verifying, .verificationPassed): return .committed
        case (.verifying, .verificationFailed): return .failed

        case (_, .error) where !from.isTerminal: return .failed
        case (_, .cancel) where !from.isTerminal: return .cancelled

        case (.failed, .retry), (.cancelled, .retry): return .queued

        // The phone-side conversion cannot be resumed, so it restarts; every other live state
        // is picked up again where it was.
        case (.convertingOnPhone, .interrupted): return .queued
        case (.queued, .interrupted), (.uploading, .interrupted), (.encodingOnPC, .interrupted),
             (.downloading, .interrupted), (.verifying, .interrupted):
            return from

        default:
            throw JobTransitionError.illegal(from: from, event: on)
        }
    }
}

public enum JobHistory {
    /// The failed and cancelled jobs still worth showing, latest change first. Converting a video
    /// again makes a new job, so an older one for the same video and rendition has been replaced.
    public static func notConverted(_ jobs: [Job]) -> [Job] {
        var latest: [String: Date] = [:]
        for job in jobs {
            latest[key(job)] = max(latest[key(job)] ?? job.createdAt, job.createdAt)
        }
        return jobs
            .filter { ($0.state == .failed || $0.state == .cancelled) && $0.createdAt == latest[key($0)] }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    private static func key(_ job: Job) -> String {
        "\(job.photosLocalIdentifier)|\(job.role.rawValue)"
    }
}
