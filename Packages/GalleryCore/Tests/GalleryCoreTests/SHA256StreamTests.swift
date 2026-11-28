import XCTest
import GalleryCore

final class SHA256StreamTests: XCTestCase {
    private func hex(of string: String) -> String {
        var hasher = SHA256Stream()
        hasher.update(Data(string.utf8))
        return hasher.finalizeHex()
    }

    func testKnownVectors() {
        XCTAssertEqual(hex(of: "abc"),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(hex(of: ""),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    func testChunkedUpdatesEqualOneShot() {
        var hasher = SHA256Stream()
        hasher.update(Data("a".utf8))
        hasher.update(Data())
        hasher.update(Data("bc".utf8))
        XCTAssertEqual(hasher.finalizeHex(), hex(of: "abc"))
    }

    func testFinalizeDoesNotConsumeTheState() {
        var hasher = SHA256Stream()
        hasher.update(Data("abc".utf8))
        XCTAssertEqual(hasher.finalizeHex(), hasher.finalizeHex())
    }

    func testThreeMegabyteFileHashedInOneMegabyteChunksEqualsOneShotHash() throws {
        let dir = try Fixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("blob.bin")
        let bytes = Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) })
        try bytes.write(to: file)

        var oneShot = SHA256Stream()
        oneShot.update(bytes)

        XCTAssertEqual(try SHA256Stream.hashFile(at: file, chunkSize: 1 << 20), oneShot.finalizeHex())
        XCTAssertEqual(try SHA256Stream.hashFile(at: file), oneShot.finalizeHex())
    }

    func testFileWhoseSizeIsNotAMultipleOfTheChunkSize() throws {
        let dir = try Fixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("blob.bin")
        try Data("abc".utf8).write(to: file)
        XCTAssertEqual(try SHA256Stream.hashFile(at: file, chunkSize: 2), hex(of: "abc"))
    }

    func testMissingFileThrows() throws {
        let dir = try Fixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertThrowsError(try SHA256Stream.hashFile(at: dir.appendingPathComponent("nope")))
    }
}
