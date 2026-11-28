import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public struct SHA256Stream {
    private var hasher = SHA256()

    public init() {}

    public mutating func update(_ d: Data) {
        hasher.update(data: d)
    }

    public func finalizeHex() -> String {
        let digits = Array("0123456789abcdef")
        var hex = ""
        hex.reserveCapacity(64)
        for byte in hasher.finalize() {
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 0x0f)])
        }
        return hex
    }

    public static func hashFile(at url: URL, chunkSize: Int = 1 << 20) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var stream = SHA256Stream()
        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
            stream.update(chunk)
        }
        return stream.finalizeHex()
    }
}
