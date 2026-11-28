import Foundation

/// One entry per track, as four-character codes.
public struct TrackInventory: Equatable, Sendable {
    public var videoCodecs: [String]
    public var audioCodecs: [String]

    public init(videoCodecs: [String], audioCodecs: [String]) {
        self.videoCodecs = videoCodecs
        self.audioCodecs = audioCodecs
    }

    /// 0x68766331 → "hvc1". Codes that are not four printable characters come back as hex.
    public static func fourCharacterCode(_ value: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> UInt32($0)) }
        guard bytes.allSatisfy({ (0x20...0x7e).contains($0) }) else {
            return String(format: "0x%08x", value)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Core Audio calls AAC 'aac '; the file's sample entry, which the rule speaks in, is 'mp4a'.
    /// Other AAC profiles keep their own codes and so stay in Photos until they are tried.
    public static func audioCode(formatID: UInt32) -> String {
        let code = fourCharacterCode(formatID)
        return code == "aac " ? "mp4a" : code
    }

    /// The name a `Rendition.codec` uses for a video sample entry.
    public static func codecName(videoCode: String) -> String {
        switch videoCode {
        case "hvc1", "hev1": return "hevc"
        case "avc1": return "h264"
        default: return videoCode
        }
    }
}

public enum Convertibility: Equatable, Sendable {
    case convertible
    /// The reason is shown to the owner.
    case special(String)
}

public enum ConvertibilityRule {
    private static let specialSubtypes: [(subtype: String, reason: String)] = [
        ("highFrameRate", "slow-motion video"),
        ("cinematic", "Cinematic video"),
        ("spatial", "spatial video"),
    ]
    private static let videoCodecs: Set<String> = ["hvc1", "hev1", "avc1"]

    public static func evaluate(subtypes: Set<String>, tracks: TrackInventory) -> Convertibility {
        for special in specialSubtypes where subtypes.contains(special.subtype) {
            return .special(special.reason)
        }
        guard tracks.videoCodecs.count == 1, let video = tracks.videoCodecs.first else {
            return .special("unusual video tracks")
        }
        guard videoCodecs.contains(video) else {
            return .special("unsupported video format (\(video))")
        }
        guard tracks.audioCodecs.count <= 1 else {
            return .special("more than one audio track")
        }
        if let audio = tracks.audioCodecs.first, audio != "mp4a" {
            return .special("unsupported audio format (\(audio))")
        }
        return .convertible
    }
}

/// What Photos holds for a video now, as far as "is it already converted" needs.
public struct PhotosVersion: Equatable, Sendable {
    /// Photos has an edited video besides the original.
    public var hasEdit: Bool
    /// The byte size of each resource Photos holds now; a role missing here has an unknown size.
    public var sizes: [RenditionRole: Int64]

    public init(hasEdit: Bool, sizes: [RenditionRole: Int64]) {
        self.hasEdit = hasEdit
        self.sizes = sizes
    }

    /// The renditions a conversion of this video makes, the original first.
    public var roles: [RenditionRole] {
        hasEdit ? [.original, .edited] : [.original]
    }
}

/// Whether a video still needs converting. Converting a rendition again replaces its verified
/// copy in the vault, so the queue, the Convert sheet and the grid's seal all ask this.
public enum ConversionCoverage {
    /// The vault holds a conversion of `role` (not a copy stored untouched) that passed its check
    /// and was made from a resource the size of the one Photos holds now. An unknown current size
    /// counts as the same, so missing information never queues hours of converting again; deleting
    /// reads the original in full anyway. Photos' modification date is not used: iOS moves it with
    /// no change to the video. A trashed item counts as not converted: converting it again is how
    /// the owner keeps it.
    public static func isConverted(_ role: RenditionRole, in sidecar: Sidecar?, currentSize: Int64?) -> Bool {
        guard let sidecar, sidecar.trashedAt == nil else { return false }
        return sidecar.renditions.contains { rendition in
            guard rendition.role == role, isConversion(rendition) else { return false }
            return currentSize.map { $0 == rendition.originalSize } ?? true
        }
    }

    /// The renditions Photos has now that the vault holds no current conversion of, original first.
    public static func rolesToConvert(sidecar: Sidecar?, photos: PhotosVersion) -> [RenditionRole] {
        photos.roles.filter { !isConverted($0, in: sidecar, currentSize: photos.sizes[$0]) }
    }

    /// Every current rendition is converted. With the video gone from Photos (`photos` nil) the
    /// vault's own renditions are all there is: each must be a verified conversion, the
    /// original's among them.
    public static func isFullyConverted(_ sidecar: Sidecar?, photos: PhotosVersion?) -> Bool {
        guard let sidecar, sidecar.trashedAt == nil else { return false }
        guard let photos else {
            return sidecar.renditions.contains { $0.role == .original }
                && sidecar.renditions.allSatisfy(isConversion)
        }
        return rolesToConvert(sidecar: sidecar, photos: photos).isEmpty
    }

    private static func isConversion(_ rendition: Rendition) -> Bool {
        rendition.level != .untouched && rendition.verification?.passed == true
    }
}
