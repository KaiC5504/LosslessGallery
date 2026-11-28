import XCTest
import GalleryCore

final class StagedWriteTests: XCTestCase {
    private struct ReadFailure: Error, Equatable {}

    private var dir: URL!

    override func setUpWithError() throws {
        dir = try Fixtures.makeTempDirectory()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func stream(_ chunks: [String], thenFailWith error: Error? = nil)
        -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            for chunk in chunks { continuation.yield(Data(chunk.utf8)) }
            continuation.finish(throwing: error)
        }
    }

    func testWritesChunksAndReportsSizeAndHash() async throws {
        let file = dir.appendingPathComponent("out.bin")
        let result = try await StagedWrite.write(chunks: stream(["ab", "c"]), to: file)

        XCTAssertEqual(result.size, 3)
        XCTAssertEqual(result.sha256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(try Data(contentsOf: file), Data("abc".utf8))
    }

    func testEmptyStreamProducesAnEmptyFile() async throws {
        let file = dir.appendingPathComponent("out.bin")
        let result = try await StagedWrite.write(chunks: stream([]), to: file)

        XCTAssertEqual(result.size, 0)
        XCTAssertEqual(result.sha256, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testCreatesMissingParentFolders() async throws {
        let file = dir.appendingPathComponent("2026/2026-06/out.bin")
        _ = try await StagedWrite.write(chunks: stream(["x"]), to: file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testStreamErrorIsRethrownAndNoFileIsLeftBehind() async throws {
        let file = dir.appendingPathComponent("out.bin")
        do {
            _ = try await StagedWrite.write(
                chunks: stream(["first", "second"], thenFailWith: ReadFailure()), to: file)
            XCTFail("expected the stream's error")
        } catch {
            XCTAssertEqual(error as? ReadFailure, ReadFailure())
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testFailureAlsoRemovesAFileThatWasAlreadyThere() async throws {
        let file = dir.appendingPathComponent("out.bin")
        try Data("stale".utf8).write(to: file)
        do {
            _ = try await StagedWrite.write(
                chunks: stream(["new"], thenFailWith: ReadFailure()), to: file)
            XCTFail("expected the stream's error")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // A cancelled consumer sees the stream end early, which looks like success unless checked.
    func testCancellationIsAnErrorAndNoFileIsLeftBehind() async throws {
        let file = dir.appendingPathComponent("out.bin")
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(Data("partial".utf8))
        }
        let writer = Task { try await StagedWrite.write(chunks: chunks, to: file) }
        try await Task.sleep(nanoseconds: 200_000_000)
        writer.cancel()

        let outcome = await writer.result
        switch outcome {
        case .success: XCTFail("a cancelled write must not report success")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
