import Foundation

public enum SidecarCodecError: Error, Equatable {
    case unsupportedSchema(Int)
}

public enum SidecarCodec {
    public static func encode(_ s: Sidecar) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(s)
    }

    public static func decode(_ d: Data) throws -> Sidecar {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // A newer app may have reshaped the document, so the version is read before the rest:
        // the caller should hear "unsupported", not a decoding error about some field.
        let version = try decoder.decode(SchemaProbe.self, from: d).schemaVersion
        guard version <= Sidecar.currentSchema else {
            throw SidecarCodecError.unsupportedSchema(version)
        }
        return try decoder.decode(Sidecar.self, from: d)
    }

    private struct SchemaProbe: Decodable {
        var schemaVersion: Int
    }
}
