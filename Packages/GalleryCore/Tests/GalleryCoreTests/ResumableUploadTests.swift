import XCTest
import GalleryCore

/// Follows the helper's offset and hash rules (`server.py` upload and complete), with scripted
/// faults on top.
private final class FakeHelper: @unchecked Sendable {
    enum PutFault {
        /// A third of the chunk lands, then the connection drops.
        case partial
        case unreachable
        /// The helper loses everything past the first `keep` bytes and says so.
        case lose(keep: Int)
        /// 409 naming the offset that was just sent.
        case sameOffset
        /// 200 without moving forward.
        case stuck
        /// 409s that alternate between two offsets.
        case alternate(Int64, Int64)
    }

    /// Thrown instead of answering once the phone has clearly stopped making progress.
    struct Looping: Error {}

    enum CompleteFault {
        case corrupt
        case alreadyQueuedWithOtherHash
    }

    var data: Data
    var size: Int64 = 0
    var queued = false
    var putFaults: [PutFault] = []
    var alternating: (Int64, Int64)?
    var completeFaults: [CompleteFault] = []
    struct Put {
        var offset: Int64
        var count: Int
    }

    var puts: [Put] = []
    var creates = 0
    var completes = 0

    init(prefill: Data = Data()) {
        data = prefill
    }

    func create(size: Int64) -> Int64 {
        creates += 1
        self.size = size
        return Int64(data.count)
    }

    func put(_ chunk: Data, offset: Int64) throws -> Int64 {
        puts.append(Put(offset: offset, count: chunk.count))
        guard puts.count <= 1_000 else { throw Looping() }
        if let pair = alternating {
            alternating = (pair.1, pair.0)
            throw HelperError.conflict(received: pair.0)
        }
        if queued || offset != Int64(data.count) {
            throw HelperError.conflict(received: Int64(data.count))
        }
        if !putFaults.isEmpty {
            switch putFaults.removeFirst() {
            case .partial:
                data.append(chunk.prefix(chunk.count / 3))
                throw HelperError.unreachable
            case .unreachable:
                throw HelperError.unreachable
            case .lose(let keep):
                data = data.prefix(keep)
                throw HelperError.conflict(received: Int64(data.count))
            case .sameOffset:
                throw HelperError.conflict(received: offset)
            case .stuck:
                return offset
            case .alternate(let a, let b):
                alternating = (b, a)
                throw HelperError.conflict(received: a)
            }
        }
        data.append(chunk)
        return Int64(data.count)
    }

    func complete(_ sha256: String) throws {
        completes += 1
        if !completeFaults.isEmpty {
            switch completeFaults.removeFirst() {
            case .corrupt:
                data = Data()
                throw HelperError.conflict(received: 0)
            case .alreadyQueuedWithOtherHash:
                throw HelperError.conflict(received: size)
            }
        }
        guard Int64(data.count) == size else { throw HelperError.conflict(received: Int64(data.count)) }
        var hasher = SHA256Stream()
        hasher.update(data)
        guard hasher.finalizeHex() == sha256 else {
            data = Data()
            throw HelperError.conflict(received: 0)
        }
        queued = true
    }
}

final class ResumableUploadTests: XCTestCase {
    private var reads = 0
    private var waits: [UInt64] = []
    private var progress: [Int64] = []

    private func source(_ size: Int) -> Data {
        Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    }

    private func sha256(_ data: Data) -> String {
        var hasher = SHA256Stream()
        hasher.update(data)
        return hasher.finalizeHex()
    }

    /// The original is read in pieces of `piece` bytes and sent in chunks of `chunk` bytes.
    private func upload(_ original: Data, to helper: FakeHelper, chunk: Int = 4, piece: Int = 4,
                        total: Int64? = nil) async throws -> String {
        let upload = ResumableUpload(
            total: total ?? Int64(original.count), chunkSize: chunk,
            read: {
                self.reads += 1
                return AsyncThrowingStream { continuation in
                    var index = 0
                    while index < original.count {
                        continuation.yield(original.subdata(in: index..<min(index + piece, original.count)))
                        index += piece
                    }
                    continuation.finish()
                }
            },
            create: { helper.create(size: total ?? Int64(original.count)) },
            put: { chunk, offset in try helper.put(chunk, offset: offset) },
            complete: { sha256 in try helper.complete(sha256) },
            progress: { done, _ in self.progress.append(done) },
            wait: { self.waits.append($0) })
        return try await upload.run()
    }

    private func assertAccepted(_ hash: String, _ original: Data, _ helper: FakeHelper,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(hash, sha256(original), file: file, line: line)
        XCTAssertEqual(helper.data, original, file: file, line: line)
        XCTAssertTrue(helper.queued, file: file, line: line)
        XCTAssertEqual(progress.last, Int64(original.count), file: file, line: line)
    }

    private func expect(_ failure: Error, _ operation: () async throws -> String,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await operation()
            XCTFail("expected \(failure)", file: file, line: line)
        } catch {
            XCTAssertEqual("\(error)", "\(failure)", file: file, line: line)
        }
    }

    func testPlainUpload() async throws {
        let original = source(10)
        let helper = FakeHelper()
        assertAccepted(try await upload(original, to: helper), original, helper)
        XCTAssertEqual(helper.puts.map(\.offset), [0, 4, 8])
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(helper.completes, 1)
        XCTAssertEqual(progress, [0, 4, 8, 10])
    }

    func testResumesFromWhatTheHelperHolds() async throws {
        let original = source(10)
        let helper = FakeHelper(prefill: original.prefix(5))
        assertAccepted(try await upload(original, to: helper), original, helper)
        XCTAssertEqual(helper.puts.map(\.offset), [5, 8])
        XCTAssertEqual(helper.puts.map(\.count), [3, 2])
        XCTAssertEqual(reads, 1)
    }

    func testAPartlyDeliveredChunkIsResentFromTheHelpersOffset() async throws {
        let original = source(12)
        let helper = FakeHelper()
        helper.putFaults = [.partial]
        assertAccepted(try await upload(original, to: helper, chunk: 6, piece: 6), original, helper)
        // The retry at 0 is refused with the true offset (2), and the rest of the piece follows.
        XCTAssertEqual(helper.puts.map(\.offset), [0, 0, 2, 6])
        XCTAssertEqual(waits, [2])
        XCTAssertEqual(reads, 1)
    }

    func testHashMismatchOnceSendsEverythingAgain() async throws {
        let original = source(9)
        let helper = FakeHelper()
        helper.completeFaults = [.corrupt]
        assertAccepted(try await upload(original, to: helper), original, helper)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(helper.completes, 2)
    }

    func testHashMismatchTwiceStops() async {
        let original = source(3)
        let helper = FakeHelper()
        helper.completeFaults = [.corrupt, .corrupt]
        await expect(UploadFailure.helperCopyDiffers) { try await self.upload(original, to: helper) }
        XCTAssertEqual(reads, 2)
    }

    func testNothingIsSentWhenTheHelperHasItAll() async throws {
        let original = source(7)
        let helper = FakeHelper(prefill: original)
        assertAccepted(try await upload(original, to: helper), original, helper)
        XCTAssertTrue(helper.puts.isEmpty)
        XCTAssertEqual(reads, 1)
    }

    func testOneByteOriginal() async throws {
        let original = source(1)
        let helper = FakeHelper()
        assertAccepted(try await upload(original, to: helper), original, helper)
        XCTAssertEqual(helper.puts.count, 1)
    }

    func testHelperThatLosesBytesBehindTheReadForcesAFreshRead() async throws {
        let original = source(10)
        let helper = FakeHelper(prefill: original.prefix(9))
        helper.putFaults = [.lose(keep: 1)]
        assertAccepted(try await upload(original, to: helper), original, helper)
        XCTAssertEqual(reads, 2)
    }

    func testConflictAtTheOffsetJustSentStops() async {
        let original = source(3)
        let helper = FakeHelper()
        helper.putFaults = [.sameOffset]
        await expect(UploadFailure.helperOutOfStep) { try await self.upload(original, to: helper) }
        XCTAssertEqual(helper.puts.count, 1)
    }

    func testSuccessThatDoesNotMoveForwardStops() async {
        let original = source(10)
        let helper = FakeHelper()
        helper.putFaults = [.stuck]
        await expect(UploadFailure.helperOutOfStep) { try await self.upload(original, to: helper) }
        XCTAssertEqual(helper.puts.count, 1)
    }

    func testConflictsGoingRoundInCirclesStop() async {
        let original = source(12)
        let helper = FakeHelper(prefill: original.prefix(2))
        // From 2 the helper claims 5, then 3, then 5 again... all inside one piece.
        helper.putFaults = [.alternate(5, 3)]
        await expect(UploadFailure.helperOutOfStep) {
            try await self.upload(original, to: helper, chunk: 12, piece: 12)
        }
        XCTAssertLessThanOrEqual(helper.puts.count, 2 + ResumableUpload.maxStalledResyncs)
    }

    func testAHelperThatAlreadyQueuedAnotherHashStopsAtOnce() async {
        let original = source(8)
        let helper = FakeHelper()
        helper.completeFaults = [.alreadyQueuedWithOtherHash]
        await expect(UploadFailure.helperCopyDiffers) { try await self.upload(original, to: helper) }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(helper.completes, 1)
    }

    func testManyDroppedConnectionsThatMakeProgressStillFinish() async throws {
        let original = source(40)
        let helper = FakeHelper()
        helper.putFaults = Array(repeating: .partial, count: 8)
        assertAccepted(try await upload(original, to: helper, chunk: 8, piece: 8), original, helper)
        XCTAssertEqual(reads, 1)
    }

    func testUnreachableIsRetriedFiveTimesThenThrown() async {
        let original = source(4)
        let helper = FakeHelper()
        helper.putFaults = Array(repeating: .unreachable, count: 6)
        await expect(HelperError.unreachable) { try await self.upload(original, to: helper) }
        XCTAssertEqual(waits, ResumableUpload.retryDelays)
        XCTAssertEqual(helper.puts.count, 6)
    }

    func testUnreachableThenBackGoesOn() async throws {
        let original = source(8)
        let helper = FakeHelper()
        helper.putFaults = [.unreachable, .unreachable]
        assertAccepted(try await upload(original, to: helper), original, helper)
        XCTAssertEqual(waits, [2, 4])
    }

    func testPiecesNeedNotLineUpWithChunks() async throws {
        let original = source(23)
        let helper = FakeHelper(prefill: original.prefix(6))
        assertAccepted(try await upload(original, to: helper, chunk: 4, piece: 5), original, helper)
        XCTAssertTrue(helper.puts.allSatisfy { $0.count <= 4 })
    }

    func testAnOriginalThatIsNotTheSizePhotosReportedStops() async {
        let original = source(10)
        await expect(UploadFailure.sizeChanged(expected: 8, read: 10)) {
            try await self.upload(original, to: FakeHelper(), total: 8)
        }
        await expect(UploadFailure.sizeChanged(expected: 12, read: 10)) {
            try await self.upload(original, to: FakeHelper(), total: 12)
        }
    }

    func testAnOffsetOutsideTheVideoStops() async {
        let original = source(4)
        let helper = FakeHelper(prefill: source(6))
        await expect(UploadFailure.helperOutOfStep) { try await self.upload(original, to: helper) }
    }
}
