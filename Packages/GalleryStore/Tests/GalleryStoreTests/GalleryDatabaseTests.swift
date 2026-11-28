import XCTest
import GalleryCore
import GalleryStore

final class GalleryDatabaseTests: XCTestCase {
    private var db: GalleryDatabase!

    override func setUpWithError() throws {
        db = try GalleryDatabase.inMemory()
    }

    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    private func uuid(_ n: Int) -> UUID {
        let digits = String(n)
        return UUID(uuidString: "00000000-0000-4000-8000-" + String(repeating: "0", count: 12 - digits.count) + digits)!
    }

    private func sidecar(_ n: Int, captured: String?, photos: String? = nil, favorite: Bool = false) -> Sidecar {
        Sidecar(
            itemID: uuid(n),
            photosLocalIdentifier: photos ?? "photos-\(n)",
            originalFilename: "IMG_\(n).MOV",
            captureDate: captured.map(date),
            isFavorite: favorite,
            mediaKind: .video,
            renditions: [
                Rendition(role: .original, masterFilename: "IMG_\(n).mp4", level: .looksIdentical,
                          codec: "av1", originalSize: 4_000, masterSize: 1_000,
                          originalSHA256: String(repeating: "ab", count: 32),
                          masterSHA256: String(repeating: "cd", count: 32),
                          pixelWidth: 1920, pixelHeight: 1080, durationSeconds: 60, frameCount: 1800),
            ])
    }

    /// Stores fine, but this version's `SidecarCodec.decode` refuses it.
    private func fromNewerApp(_ n: Int) -> Sidecar {
        var future = sidecar(n, captured: nil)
        future.schemaVersion = Sidecar.currentSchema + 1
        return future
    }

    private func job(_ n: Int, route: JobRoute = .pcAV1, state: JobState = .queued,
                     created: String = "2026-06-27T12:00:00Z") -> Job {
        Job(id: uuid(n), photosLocalIdentifier: "photos-\(n)", role: .original, route: route,
            preset: "balanced", state: state, bytesDone: 10, bytesTotal: 100,
            createdAt: date(created), updatedAt: date(created))
    }

    func testItemsAreNewestFirstWithUndatedLast() throws {
        try db.upsert(sidecar(1, captured: "2026-06-01T10:00:00Z"), sidecarRelativePath: "2026/2026-06/a.json")
        try db.upsert(sidecar(2, captured: nil), sidecarRelativePath: "undated/b.json")
        try db.upsert(sidecar(3, captured: "2026-06-27T10:00:00Z"), sidecarRelativePath: "2026/2026-06/c.json")
        try db.upsert(sidecar(4, captured: "2025-01-01T10:00:00Z"), sidecarRelativePath: "2025/2025-01/d.json")

        XCTAssertEqual(try db.items().map(\.sidecar.itemID), [uuid(3), uuid(1), uuid(4), uuid(2)])
    }

    func testItemsRoundTripTheSidecarAndItsPath() throws {
        let original = sidecar(1, captured: "2026-06-27T12:26:44Z", favorite: true)
        try db.upsert(original, sidecarRelativePath: "2026/2026-06/a.json")

        XCTAssertEqual(try db.items(), [ItemRecord(sidecar: original, sidecarRelativePath: "2026/2026-06/a.json")])
    }

    func testUpsertingTwiceKeepsOneRowWithTheLatestValues() throws {
        try db.upsert(sidecar(1, captured: "2026-06-01T10:00:00Z"), sidecarRelativePath: "old.json")
        try db.upsert(sidecar(1, captured: "2026-06-02T10:00:00Z", favorite: true), sidecarRelativePath: "new.json")

        let items = try db.items()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.sidecarRelativePath, "new.json")
        XCTAssertEqual(items.first?.sidecar.isFavorite, true)
        XCTAssertEqual(items.first?.sidecar.captureDate, date("2026-06-02T10:00:00Z"))
    }

    func testItemLookupByPhotosIdentifier() throws {
        try db.upsert(sidecar(1, captured: nil, photos: "A/L0/001"), sidecarRelativePath: "a.json")
        try db.upsert(sidecar(2, captured: nil, photos: "B/L0/001"), sidecarRelativePath: "b.json")

        XCTAssertEqual(try db.item(photosLocalIdentifier: "B/L0/001")?.sidecar.itemID, uuid(2))
        XCTAssertNil(try db.item(photosLocalIdentifier: "C/L0/001"))
    }

    func testItemWithoutPhotosIdentifierIsStored() throws {
        var imported = sidecar(1, captured: nil)
        imported.photosLocalIdentifier = nil
        try db.upsert(imported, sidecarRelativePath: "a.json")

        XCTAssertEqual(try db.items().first?.sidecar, imported)
    }

    func testRebuildIndexReplacesEverythingAndLeavesJobsAlone() throws {
        try db.upsert(sidecar(1, captured: "2026-06-01T10:00:00Z"), sidecarRelativePath: "stale.json")
        try db.enqueue(job(1))

        try db.rebuildIndex(from: [
            ScannedSidecar(relativePath: "x.json", sidecar: sidecar(2, captured: "2026-06-02T10:00:00Z")),
            ScannedSidecar(relativePath: "y.json", sidecar: sidecar(3, captured: nil)),
        ])

        XCTAssertEqual(try db.items().map(\.sidecar.itemID), [uuid(2), uuid(3)])
        XCTAssertEqual(try db.items().map(\.sidecarRelativePath), ["x.json", "y.json"])
        XCTAssertEqual(try db.jobs().count, 1)
    }

    func testRebuildIndexFromNothingEmptiesTheIndex() throws {
        try db.upsert(sidecar(1, captured: nil), sidecarRelativePath: "a.json")
        try db.rebuildIndex(from: [])
        XCTAssertEqual(try db.items(), [])
    }

    func testMergeIndexKeepsUnscannedRowsUpdatesScannedOnesAndAddsNewOnes() throws {
        try db.upsert(sidecar(1, captured: "2026-06-01T10:00:00Z"), sidecarRelativePath: "kept.json")
        try db.upsert(sidecar(2, captured: "2026-06-02T10:00:00Z"), sidecarRelativePath: "old.json")
        try db.enqueue(job(1))

        try db.mergeIndex(from: [
            ScannedSidecar(relativePath: "new.json",
                           sidecar: sidecar(2, captured: "2026-06-02T10:00:00Z", favorite: true)),
            ScannedSidecar(relativePath: "added.json", sidecar: sidecar(3, captured: "2026-06-03T10:00:00Z")),
        ])

        let items = try db.items()
        XCTAssertEqual(items.map(\.sidecar.itemID), [uuid(3), uuid(2), uuid(1)])
        XCTAssertEqual(items.map(\.sidecarRelativePath), ["added.json", "new.json", "kept.json"])
        XCTAssertEqual(items.map(\.sidecar.isFavorite), [false, true, false])
        XCTAssertEqual(try db.jobs().count, 1)
    }

    func testMergeIndexFromNothingChangesNothing() throws {
        try db.upsert(sidecar(1, captured: nil), sidecarRelativePath: "a.json")
        try db.mergeIndex(from: [])
        XCTAssertEqual(try db.items().map(\.sidecar.itemID), [uuid(1)])
    }

    func testUndecodableRowIsSkippedCountedAndSurvivesAMerge() throws {
        try db.upsert(sidecar(1, captured: "2026-06-01T10:00:00Z"), sidecarRelativePath: "a.json")
        try db.upsert(fromNewerApp(2), sidecarRelativePath: "b.json")

        XCTAssertEqual(try db.items().map(\.sidecar.itemID), [uuid(1)])
        XCTAssertEqual(try db.undecodableItemCount(), 1)

        try db.mergeIndex(from: [ScannedSidecar(relativePath: "c.json", sidecar: sidecar(3, captured: nil))])

        XCTAssertEqual(try db.items().map(\.sidecar.itemID), [uuid(1), uuid(3)])
        XCTAssertEqual(try db.undecodableItemCount(), 1)
    }

    func testUndecodableCountIsZeroWhenEveryRowDecodes() throws {
        try db.upsert(sidecar(1, captured: nil), sidecarRelativePath: "a.json")
        XCTAssertEqual(try db.undecodableItemCount(), 0)
    }

    func testLookingUpAnUndecodableRowByPhotosIdentifierThrows() throws {
        try db.upsert(fromNewerApp(2), sidecarRelativePath: "b.json")
        XCTAssertThrowsError(try db.item(photosLocalIdentifier: "photos-2"))
    }

    func testObserveItemsSkipsUndecodableRows() async throws {
        let db = try XCTUnwrap(self.db)
        try db.upsert(fromNewerApp(2), sidecarRelativePath: "b.json")
        try db.upsert(sidecar(1, captured: nil), sidecarRelativePath: "a.json")

        // A failing observation ends the stream, so this returns nil instead of hanging.
        let stream = db.observeItems()
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next()

        XCTAssertEqual(first?.map(\.sidecar.itemID), [uuid(1)])
    }

    func testDeleteRemovesOnlyThatItem() throws {
        try db.upsert(sidecar(1, captured: nil), sidecarRelativePath: "a.json")
        try db.upsert(sidecar(2, captured: nil), sidecarRelativePath: "b.json")

        try db.delete(itemID: uuid(1))

        XCTAssertEqual(try db.items().map(\.sidecar.itemID), [uuid(2)])
        XCTAssertNil(try db.item(photosLocalIdentifier: "photos-1"))
    }

    func testDeletingAnUnknownItemIsNotAnError() throws {
        XCTAssertNoThrow(try db.delete(itemID: uuid(99)))
    }

    func testObserveItemsEmitsTheCurrentAndLaterContents() async throws {
        let db = try XCTUnwrap(self.db)
        let first = Task { () -> [ItemRecord] in
            for await records in db.observeItems() where records.count == 1 { return records }
            return []
        }
        let second = Task { () -> [ItemRecord] in
            for await records in db.observeItems() where records.count == 2 { return records }
            return []
        }
        // Without this, a missed emission would hang the run instead of failing the test.
        let watchdog = Task {
            try await Task.sleep(nanoseconds: 20_000_000_000)
            first.cancel()
            second.cancel()
        }
        defer { watchdog.cancel() }

        try db.upsert(sidecar(1, captured: "2026-06-01T10:00:00Z"), sidecarRelativePath: "a.json")
        let afterOne = await first.value
        try db.upsert(sidecar(2, captured: "2026-06-02T10:00:00Z"), sidecarRelativePath: "b.json")
        let afterTwo = await second.value

        XCTAssertEqual(afterOne.map(\.sidecar.itemID), [uuid(1)])
        XCTAssertEqual(afterTwo.map(\.sidecar.itemID), [uuid(2), uuid(1)])
    }

    func testEnqueuedJobIsReadBackUnchanged() throws {
        var queued = job(1)
        queued.originalSHA256 = String(repeating: "ef", count: 32)
        queued.lastError = "earlier problem"
        queued.attempts = 2
        try db.enqueue(queued)

        XCTAssertEqual(try db.jobs(), [queued])
    }

    func testJobsComeOldestFirstAndCanBeFilteredByState() throws {
        try db.enqueue(job(1, created: "2026-06-27T12:00:02Z"))
        try db.enqueue(job(2, state: .uploading, created: "2026-06-27T12:00:00Z"))
        try db.enqueue(job(3, created: "2026-06-27T12:00:01Z"))

        XCTAssertEqual(try db.jobs().map(\.id), [uuid(2), uuid(3), uuid(1)])
        XCTAssertEqual(try db.jobs(in: [.queued]).map(\.id), [uuid(3), uuid(1)])
        XCTAssertEqual(try db.jobs(in: [.queued, .uploading]).count, 3)
        XCTAssertEqual(try db.jobs(in: []), [])
        XCTAssertEqual(try db.jobs(in: [.failed]), [])
    }

    func testJobsCreatedAtTheSameInstantKeepInsertionOrder() throws {
        for n in [5, 3, 4] { try db.enqueue(job(n)) }
        XCTAssertEqual(try db.jobs().map(\.id), [uuid(5), uuid(3), uuid(4)])
    }

    func testApplyStartPersistsTheNewState() throws {
        try db.enqueue(job(1, route: .pcAV1))
        try db.enqueue(job(2, route: .phoneHEVC))

        XCTAssertEqual(try db.apply(.start, toJob: uuid(1)).state, .uploading)
        XCTAssertEqual(try db.apply(.start, toJob: uuid(2)).state, .convertingOnPhone)

        let states = Dictionary(uniqueKeysWithValues: try db.jobs().map { ($0.id, $0.state) })
        XCTAssertEqual(states, [uuid(1): .uploading, uuid(2): .convertingOnPhone])
    }

    func testApplyReturnsWhatWasStored() throws {
        try db.enqueue(job(1))
        let returned = try db.apply(.start, toJob: uuid(1))
        XCTAssertEqual(try db.jobs(), [returned])
    }

    func testApplyBumpsUpdatedAtAndKeepsCreatedAt() throws {
        let queued = job(1)
        try db.enqueue(queued)

        let started = try db.apply(.start, toJob: uuid(1))

        XCTAssertGreaterThan(started.updatedAt, queued.updatedAt)
        XCTAssertEqual(started.createdAt, queued.createdAt)
    }

    func testIllegalEventThrowsAndLeavesTheRowUnchanged() throws {
        let queued = job(1)
        try db.enqueue(queued)

        XCTAssertThrowsError(try db.apply(.uploadFinished, toJob: uuid(1))) { error in
            XCTAssertEqual(error as? JobTransitionError, .illegal(from: .queued, event: .uploadFinished))
        }

        XCTAssertEqual(try db.jobs(), [queued])
    }

    func testApplyToAnUnknownJobThrows() throws {
        XCTAssertThrowsError(try db.apply(.start, toJob: uuid(9))) { error in
            XCTAssertEqual(error as? GalleryDatabaseError, .jobNotFound(uuid(9)))
        }
    }

    func testErrorAndVerificationFailureStoreTheirMessage() throws {
        try db.enqueue(job(1, state: .uploading))
        try db.enqueue(job(2, state: .verifying))

        let errored = try db.apply(.error("helper unreachable"), toJob: uuid(1))
        let rejected = try db.apply(.verificationFailed("ssim 0.91 < 0.98"), toJob: uuid(2))

        XCTAssertEqual(errored.state, .failed)
        XCTAssertEqual(errored.lastError, "helper unreachable")
        XCTAssertEqual(rejected.state, .failed)
        XCTAssertEqual(rejected.lastError, "ssim 0.91 < 0.98")
        XCTAssertEqual(try db.jobs().map(\.lastError), ["helper unreachable", "ssim 0.91 < 0.98"])
    }

    func testRetryCountsTheAttemptAndClearsTheError() throws {
        var failed = job(1, state: .failed)
        failed.lastError = "helper unreachable"
        failed.attempts = 1
        try db.enqueue(failed)

        let retried = try db.apply(.retry, toJob: uuid(1))

        XCTAssertEqual(retried.state, .queued)
        XCTAssertEqual(retried.attempts, 2)
        XCTAssertNil(retried.lastError)
        XCTAssertNil(try db.jobs().first?.lastError)
    }

    func testOtherEventsLeaveErrorAndAttemptsAlone() throws {
        var uploading = job(1, state: .uploading)
        uploading.lastError = "kept"
        uploading.attempts = 1
        try db.enqueue(uploading)

        let next = try db.apply(.uploadFinished, toJob: uuid(1))

        XCTAssertEqual(next.state, .encodingOnPC)
        XCTAssertEqual(next.lastError, "kept")
        XCTAssertEqual(next.attempts, 1)
    }

    func testUpdateProgressAndOriginalHashArePersisted() throws {
        try db.enqueue(job(1, state: .uploading))

        try db.updateProgress(job: uuid(1), bytesDone: 4_096, bytesTotal: 8_192)
        try db.setOriginalHash(job: uuid(1), sha256: String(repeating: "ab", count: 32))

        let stored = try XCTUnwrap(try db.jobs().first)
        XCTAssertEqual(stored.bytesDone, 4_096)
        XCTAssertEqual(stored.bytesTotal, 8_192)
        XCTAssertEqual(stored.originalSHA256, String(repeating: "ab", count: 32))
        XCTAssertEqual(stored.state, .uploading)
    }

    func testProgressForAnUnknownJobThrows() throws {
        XCTAssertThrowsError(try db.updateProgress(job: uuid(9), bytesDone: 1, bytesTotal: 2))
        XCTAssertThrowsError(try db.setOriginalHash(job: uuid(9), sha256: "00"))
    }

    func testRecoverMovesPhoneConversionBackToQueuedAndLeavesTheRest() throws {
        try db.enqueue(job(1, route: .phoneHEVC, state: .convertingOnPhone))
        try db.enqueue(job(2, state: .uploading))
        try db.enqueue(job(3, state: .verifying))
        try db.enqueue(job(4, state: .committed))
        try db.enqueue(job(5, state: .failed))
        try db.enqueue(job(6, state: .cancelled))

        let recovered = try db.recoverInterruptedJobs()

        XCTAssertEqual(recovered.map(\.id), [uuid(1), uuid(2), uuid(3)])
        let states = Dictionary(uniqueKeysWithValues: try db.jobs().map { ($0.id, $0.state) })
        XCTAssertEqual(states, [
            uuid(1): .queued, uuid(2): .uploading, uuid(3): .verifying,
            uuid(4): .committed, uuid(5): .failed, uuid(6): .cancelled,
        ])
        XCTAssertEqual(recovered.map(\.state), [.queued, .uploading, .verifying])
    }

    func testRecoverWithNothingToRecoverReturnsNothing() throws {
        try db.enqueue(job(1, state: .committed))
        XCTAssertEqual(try db.recoverInterruptedJobs(), [])
    }

    func testFileDatabasePersistsAcrossReopenAndCreatesItsFolder() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("GalleryStoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("db/gallery.sqlite")

        do {
            let first = try GalleryDatabase(url: url)
            try first.upsert(sidecar(1, captured: nil), sidecarRelativePath: "a.json")
            try first.enqueue(job(1))
        }
        let reopened = try GalleryDatabase(url: url)

        XCTAssertEqual(try reopened.items().map(\.sidecar.itemID), [uuid(1)])
        XCTAssertEqual(try reopened.jobs().map(\.id), [uuid(1)])
    }
}
