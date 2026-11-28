import Foundation

public enum MediaKind: String, Codable, Equatable, Sendable {
    case video, photo
}

public enum CompressionLevel: String, Codable, Equatable, Sendable {
    case exact, looksIdentical, untouched
}

public enum RenditionRole: String, Codable, Equatable, Sendable {
    case original, edited
}

/// Proof that the PC holds a byte-identical copy of the original video.
public struct OriginalBackup: Codable, Equatable, Sendable {
    public var pcName: String
    /// Lowercase hex of the original.
    public var sha256: String
    public var backedUpAt: Date

    public init(pcName: String, sha256: String, backedUpAt: Date) {
        self.pcName = pcName
        self.sha256 = sha256
        self.backedUpAt = backedUpAt
    }
}

public struct Sidecar: Codable, Equatable, Sendable {
    public static let currentSchema = 1

    public var schemaVersion: Int
    public var itemID: UUID
    public var photosLocalIdentifier: String?
    public var originalFilename: String
    public var captureDate: Date?
    public var latitude: Double?
    public var longitude: Double?
    public var cameraMake: String?
    public var cameraModel: String?
    public var isFavorite: Bool
    public var mediaKind: MediaKind
    public var renditions: [Rendition]
    /// Titles of the Photos albums the original was in when it was last seen there.
    public var albums: [String]?
    public var trashedAt: Date?

    public init(
        schemaVersion: Int = Sidecar.currentSchema,
        itemID: UUID,
        photosLocalIdentifier: String? = nil,
        originalFilename: String,
        captureDate: Date? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        isFavorite: Bool = false,
        mediaKind: MediaKind,
        renditions: [Rendition],
        albums: [String]? = nil,
        trashedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.itemID = itemID
        self.photosLocalIdentifier = photosLocalIdentifier
        self.originalFilename = originalFilename
        self.captureDate = captureDate
        self.latitude = latitude
        self.longitude = longitude
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.isFavorite = isFavorite
        self.mediaKind = mediaKind
        self.renditions = renditions
        self.albums = albums
        self.trashedAt = trashedAt
    }
}

public struct Rendition: Codable, Equatable, Sendable {
    public var role: RenditionRole
    /// Relative to the sidecar's folder.
    public var masterFilename: String
    public var level: CompressionLevel
    /// "av1", "hevc", "h264".
    public var codec: String
    public var originalSize: Int64
    public var masterSize: Int64
    /// Lowercase hex.
    public var originalSHA256: String
    public var masterSHA256: String
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var durationSeconds: Double
    public var frameCount: Int
    public var originalDeletedAt: Date?
    public var verification: VerificationRecord?
    public var originalBackup: OriginalBackup?

    public init(
        role: RenditionRole,
        masterFilename: String,
        level: CompressionLevel,
        codec: String,
        originalSize: Int64,
        masterSize: Int64,
        originalSHA256: String,
        masterSHA256: String,
        pixelWidth: Int,
        pixelHeight: Int,
        durationSeconds: Double,
        frameCount: Int,
        originalDeletedAt: Date? = nil,
        verification: VerificationRecord? = nil,
        originalBackup: OriginalBackup? = nil
    ) {
        self.role = role
        self.masterFilename = masterFilename
        self.level = level
        self.codec = codec
        self.originalSize = originalSize
        self.masterSize = masterSize
        self.originalSHA256 = originalSHA256
        self.masterSHA256 = masterSHA256
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.frameCount = frameCount
        self.originalDeletedAt = originalDeletedAt
        self.verification = verification
        self.originalBackup = originalBackup
    }
}

public struct VerificationRecord: Codable, Equatable, Sendable {
    public var verifiedAt: Date
    public var decodedFrameCount: Int
    public var frameCountMatches: Bool
    public var timestampsMatch: Bool
    public var audioIdentical: Bool
    public var ssimMean: Double
    public var ssimWorst: Double
    public var ssimMeanThreshold: Double
    public var ssimWorstThreshold: Double
    public var helperVMAFMean: Double?
    public var helperVMAFWorst1Percent: Double?
    /// "av1_nvenc cq=30", "videotoolbox hevc x0.5".
    public var encoder: String
    public var passed: Bool
    public var failureReason: String?
    /// Mean and worst CbCr difference in 10-bit code values; nil on records saved before the check existed.
    public var chromaMean: Double?
    public var chromaWorst: Double?

    public init(
        verifiedAt: Date,
        decodedFrameCount: Int,
        frameCountMatches: Bool,
        timestampsMatch: Bool,
        audioIdentical: Bool,
        ssimMean: Double,
        ssimWorst: Double,
        ssimMeanThreshold: Double,
        ssimWorstThreshold: Double,
        helperVMAFMean: Double? = nil,
        helperVMAFWorst1Percent: Double? = nil,
        encoder: String,
        passed: Bool,
        failureReason: String? = nil,
        chromaMean: Double? = nil,
        chromaWorst: Double? = nil
    ) {
        self.verifiedAt = verifiedAt
        self.decodedFrameCount = decodedFrameCount
        self.frameCountMatches = frameCountMatches
        self.timestampsMatch = timestampsMatch
        self.audioIdentical = audioIdentical
        self.ssimMean = ssimMean
        self.ssimWorst = ssimWorst
        self.ssimMeanThreshold = ssimMeanThreshold
        self.ssimWorstThreshold = ssimWorstThreshold
        self.helperVMAFMean = helperVMAFMean
        self.helperVMAFWorst1Percent = helperVMAFWorst1Percent
        self.encoder = encoder
        self.passed = passed
        self.failureReason = failureReason
        self.chromaMean = chromaMean
        self.chromaWorst = chromaWorst
    }
}
