import Foundation

public enum PairingPayloadError: Error, Equatable, Sendable {
    case notAPairingCode
    case unsupportedVersion
    case notLocal

    public var message: String {
        switch self {
        case .notAPairingCode:
            return "This is not a Lossless Gallery pairing code."
        case .unsupportedVersion:
            return "This pairing code comes from a newer helper. Update Lossless Gallery, then scan it again."
        case .notLocal:
            return "This pairing code points outside your home network, so it was not used."
        }
    }
}

/// What the helper's QR code carries. The code is a secret and the fingerprint decides which PC is
/// trusted, so neither appears in any description of this value.
public struct PairingPayload: Equatable, Sendable {
    public let endpoint: LocalEndpoint
    /// Lowercase hex SHA-256 of the helper certificate's DER bytes.
    public let fingerprint: String
    public let code: String
    public let name: String

    public init(json: Data) throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let raw: Raw
        do {
            raw = try decoder.decode(Raw.self, from: json)
        } catch {
            throw PairingPayloadError.notAPairingCode
        }
        guard raw.v == 1 else { throw PairingPayloadError.unsupportedVersion }
        let name = raw.name.trimmingCharacters(in: .whitespaces)
        guard Self.isHex(raw.fp, count: 64), Self.isHex(raw.code, count: 32),
              (1...65535).contains(raw.port),
              (1...128).contains(name.count),
              name.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f }) else {
            throw PairingPayloadError.notAPairingCode
        }
        guard let endpoint = LocalEndpoint(host: raw.host, port: UInt16(raw.port)) else {
            throw PairingPayloadError.notLocal
        }
        self.endpoint = endpoint
        fingerprint = raw.fp.lowercased()
        code = raw.code
        self.name = name
    }

    private struct Raw: Decodable {
        let v: Int
        let host: String
        let port: Int
        let fp: String
        let code: String
        let name: String
    }

    private static func isHex(_ text: String, count: Int) -> Bool {
        text.utf8.count == count && text.unicodeScalars.allSatisfy { scalar in
            ("0"..."9").contains(scalar) || ("a"..."f").contains(scalar) || ("A"..."F").contains(scalar)
        }
    }
}

extension PairingPayload: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "PairingPayload(name: \(name), host: \(endpoint.host), port: \(endpoint.port))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["name": name, "endpoint": endpoint])
    }
}
