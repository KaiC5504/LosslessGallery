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
