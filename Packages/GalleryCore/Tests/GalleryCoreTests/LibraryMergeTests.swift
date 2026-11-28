import XCTest
import GalleryCore

final class LibraryMergeTests: XCTestCase {
    private let day: TimeInterval = 86_400

    private func photo(_ id: String, _ date: Date?, duration: Double = 10) -> PhotoRef {
        PhotoRef(localIdentifier: id, captureDate: date, durationSeconds: duration)
    }

    private func sidecar(_ n: Int, photosID: String?, date: Date?) -> Sidecar {
        var s = Fixtures.sidecar(itemID: UUID(uuidString: "00000000-0000-4000-8000-00000000000\(n)")!,
                                 captureDate: date)
        s.photosLocalIdentifier = photosID
        return s
    }

    func testConvertedAssetStillInPhotosAppearsOnceAsConverted() {
        let date = Fixtures.captureDate
        let s = sidecar(1, photosID: "P1", date: date)
        let entries = LibraryMerge.merge(photos: [photo("P1", date), photo("P2", date - day)],
                                         vault: [s], filter: .all)
        XCTAssertEqual(entries, [.converted(s, originalStillInPhotos: true), .inPhotos(photo("P2", date - day))])
    }

    func testSidecarWhoseAssetIsGoneIsNotStillInPhotos() {
        let gone = sidecar(1, photosID: "P9", date: Fixtures.captureDate)
        let noIdentifier = sidecar(2, photosID: nil, date: Fixtures.captureDate - day)
        let entries = LibraryMerge.merge(photos: [], vault: [gone, noIdentifier], filter: .all)
        XCTAssertEqual(entries, [.converted(gone, originalStillInPhotos: false),
                                 .converted(noIdentifier, originalStillInPhotos: false)])
    }

    func testOrderIsNewestFirstThenUndatedThenByID() {
        let date = Fixtures.captureDate
        let undatedVault = sidecar(1, photosID: nil, date: nil)
        let newest = sidecar(2, photosID: nil, date: date + day)
        let entries = LibraryMerge.merge(
            photos: [photo("Z", nil), photo("B", date), photo("A", date), photo("C", date - day)],
            vault: [undatedVault, newest], filter: .all)
        XCTAssertEqual(entries.map(\.id), [
            newest.entryID,
            "photos:A", "photos:B", "photos:C",
            "photos:Z", undatedVault.entryID,
        ])
    }

    func testInPhotosFilterHidesConvertedEntries() {
        let s = sidecar(1, photosID: "P1", date: Fixtures.captureDate)
        let entries = LibraryMerge.merge(photos: [photo("P1", nil), photo("P2", nil)], vault: [s],
                                         filter: .inPhotos)
        XCTAssertEqual(entries, [.inPhotos(photo("P2", nil))])
    }

    func testConvertedFilterHidesEverythingElse() {
        let s = sidecar(1, photosID: "P1", date: Fixtures.captureDate)
        let entries = LibraryMerge.merge(photos: [photo("P1", nil), photo("P2", nil)], vault: [s],
                                         filter: .converted)
        XCTAssertEqual(entries, [.converted(s, originalStillInPhotos: true)])
    }

    func testEntriesReportTheirDateAndDuration() {
        let ref = photo("P1", Fixtures.captureDate, duration: 12.5)
        XCTAssertEqual(LibraryEntry.inPhotos(ref).captureDate, Fixtures.captureDate)
        XCTAssertEqual(LibraryEntry.inPhotos(ref).durationSeconds, 12.5)
        let s = Fixtures.sidecar()
        XCTAssertEqual(LibraryEntry.converted(s, originalStillInPhotos: false).durationSeconds, 60.5)
    }

    func testTrashedSidecarIsLeftOut() {
        var trashed = sidecar(1, photosID: nil, date: Fixtures.captureDate)
        trashed.trashedAt = Fixtures.captureDate
        let kept = sidecar(2, photosID: nil, date: Fixtures.captureDate - day)
        for filter in LibraryFilter.allCases {
            let entries = LibraryMerge.merge(photos: [], vault: [trashed, kept], filter: filter)
            XCTAssertFalse(entries.contains(.converted(trashed, originalStillInPhotos: false)), "\(filter)")
        }
        XCTAssertEqual(LibraryMerge.merge(photos: [], vault: [trashed, kept], filter: .all),
                       [.converted(kept, originalStillInPhotos: false)])
    }

    func testTrashedItemWhoseOriginalIsStillInPhotosShowsAsInPhotos() {
        var trashed = sidecar(1, photosID: "P1", date: Fixtures.captureDate)
        trashed.trashedAt = Fixtures.captureDate
        let ref = photo("P1", Fixtures.captureDate)
        XCTAssertEqual(LibraryMerge.merge(photos: [ref], vault: [trashed], filter: .all), [.inPhotos(ref)])
        XCTAssertEqual(LibraryMerge.merge(photos: [ref], vault: [trashed], filter: .inPhotos), [.inPhotos(ref)])
        XCTAssertEqual(LibraryMerge.merge(photos: [ref], vault: [trashed], filter: .converted), [])
    }

    func testByteSizeOfEachKindOfEntry() {
        let sized = PhotoRef(localIdentifier: "P1", captureDate: nil, durationSeconds: 1, byteSize: 7_000)
        XCTAssertEqual(LibraryEntry.inPhotos(sized).byteSize, 7_000)
        XCTAssertNil(LibraryEntry.inPhotos(photo("P2", nil)).byteSize)

        let both = Fixtures.sidecar(renditions: [
            Fixtures.rendition(role: .original, masterSize: 1_000),
            Fixtures.rendition(role: .edited, masterSize: 250),
        ])
        XCTAssertEqual(LibraryEntry.converted(both, originalStillInPhotos: true).byteSize, 1_250)
        XCTAssertNil(LibraryEntry.converted(Fixtures.sidecar(renditions: []), originalStillInPhotos: true).byteSize)
    }

    func testPlayableRenditionPrefersEdited() {
        let original = Fixtures.rendition(role: .original, masterFilename: "a.mov")
        let edited = Fixtures.rendition(role: .edited, masterFilename: "a.edited.mp4")
        XCTAssertEqual(Fixtures.sidecar(renditions: [original, edited]).playableRendition, edited)
        XCTAssertEqual(Fixtures.sidecar(renditions: [original]).playableRendition, original)
        XCTAssertNil(Fixtures.sidecar(renditions: []).playableRendition)
    }
}

private extension Sidecar {
    var entryID: String { LibraryEntry.converted(self, originalStillInPhotos: false).id }
}
