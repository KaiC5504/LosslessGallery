import Foundation

/// The paired PC's address: a private-range IP literal, never a host name, so nothing built from it
/// can be resolved to somewhere else.
public struct LocalEndpoint: Codable, Equatable, Sendable {
    /// Canonical spelling: strict dotted decimal, or RFC 5952 IPv6 without brackets.
    public let host: String
    public let port: UInt16

    public init?(host: String, port: UInt16) {
        guard port != 0, let canonical = Self.canonicalPrivateHost(host) else { return nil }
        self.host = canonical
        self.port = port
    }

    // Stored pairings are checked again, so an edited preferences file cannot point the app away.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let host = try container.decode(String.self, forKey: .host)
        let port = try container.decode(UInt16.self, forKey: .port)
        guard let endpoint = LocalEndpoint(host: host, port: port) else {
            throw DecodingError.dataCorruptedError(forKey: .host, in: container,
                                                   debugDescription: "Not a private-range IP literal.")
        }
        self = endpoint
    }

    /// `path` and `query` are the app's own constants and ids; anything that could change the
    /// authority or escape the path is refused.
    public func url(path: String, query: String? = nil) -> URL? {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), path.unicodeScalars.allSatisfy(Self.isPathCharacter) else { return nil }
        var text = "https://\(host.contains(":") ? "[\(host)]" : host):\(port)\(path)"
        if let query {
            guard query.unicodeScalars.allSatisfy(Self.isQueryCharacter) else { return nil }
            text += "?\(query)"
        }
        guard let url = URL(string: text), url.scheme == "https", url.port == Int(port) else { return nil }
        return url
    }

    private static func isPathCharacter(_ scalar: Unicode.Scalar) -> Bool {
        isAlphanumeric(scalar) || scalar == "/" || scalar == "-" || scalar == "_"
    }

    private static func isQueryCharacter(_ scalar: Unicode.Scalar) -> Bool {
        isAlphanumeric(scalar) || scalar == "=" || scalar == "_"
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
    }

    static func canonicalPrivateHost(_ host: String) -> String? {
        if let bytes = ipv4(host) {
            return isPrivate(bytes) ? bytes.map(String.init).joined(separator: ".") : nil
        }
        if let groups = ipv6(host) {
            return isPrivate(groups) ? canonical(groups) : nil
        }
        return nil
    }

    /// Exactly four decimal parts without leading zeros: the shortened, octal and hex spellings
    /// some resolvers accept would make "private" depend on who parses it.
    private static func ipv4(_ text: String) -> [UInt8]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard (1...3).contains(part.utf8.count),
                  part.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
                  part.count == 1 || part.first != "0",
                  let value = UInt8(part) else { return nil }
            bytes.append(value)
        }
        return bytes
    }

    /// Network and broadcast style addresses are refused too: no helper listens on them.
    private static func isPrivate(_ b: [UInt8]) -> Bool {
        guard b[3] != 0, b[3] != 255 else { return false }
        return b[0] == 10
            || (b[0] == 172 && (16...31).contains(b[1]))
            || (b[0] == 192 && b[1] == 168)
            || (b[0] == 169 && b[1] == 254)
    }

    /// Hex groups and at most one "::". Zone ids, brackets and embedded dotted IPv4 are refused
    /// rather than interpreted.
    private static func ipv6(_ text: String) -> [UInt16]? {
        let allowed = text.unicodeScalars.allSatisfy { scalar in
            scalar == ":" || ("0"..."9").contains(scalar) || ("a"..."f").contains(scalar)
                || ("A"..."F").contains(scalar)
        }
        guard !text.isEmpty, allowed else { return nil }
        let halves = text.components(separatedBy: "::")
        guard halves.count <= 2, let head = groups(halves[0]) else { return nil }
        if halves.count == 1 {
            return head.count == 8 ? head : nil
        }
        guard let tail = groups(halves[1]) else { return nil }
        let missing = 8 - head.count - tail.count
        guard missing >= 1 else { return nil }
        return head + Array(repeating: 0, count: missing) + tail
    }

    private static func groups(_ text: String) -> [UInt16]? {
        if text.isEmpty { return [] }
        var groups: [UInt16] = []
        for group in text.split(separator: ":", omittingEmptySubsequences: false) {
            guard (1...4).contains(group.count), let value = UInt16(group, radix: 16) else { return nil }
            groups.append(value)
        }
        return groups
    }

    /// fe80::/10 and fc00::/7. IPv4-mapped forms fall outside both and are refused.
    private static func isPrivate(_ groups: [UInt16]) -> Bool {
        groups[0] & 0xffc0 == 0xfe80 || groups[0] & 0xfe00 == 0xfc00
    }

    private static func canonical(_ groups: [UInt16]) -> String {
        var bestStart = -1
        var bestLength = 1
        var index = 0
        while index < groups.count {
            guard groups[index] == 0 else {
                index += 1
                continue
            }
            var end = index
            while end < groups.count, groups[end] == 0 { end += 1 }
            if end - index > bestLength {
                bestStart = index
                bestLength = end - index
            }
            index = end
        }
        let hex = groups.map { String($0, radix: 16) }
        guard bestStart >= 0 else { return hex.joined(separator: ":") }
        let head = hex[..<bestStart].joined(separator: ":")
        let tail = hex[(bestStart + bestLength)...].joined(separator: ":")
        return head + "::" + tail
    }
}
