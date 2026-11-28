import XCTest
import GalleryCore

final class LibraryArrangeTests: XCTestCase {
    private let day: TimeInterval = 86_400

    private func photo(_ id: String, daysAgo: Double = 0, size: Int64? = nil) -> LibraryEntry {
        .inPhotos(PhotoRef(localIdentifier: id, captureDate: Fixtures.captureDate - daysAgo * day,
                           durationSeconds: 10, byteSize: size))
    }

    private func converted(_ n: Int, photosID: String?, albums: [String]? = nil, masterSize: Int64 = 1_000,
                           daysAgo: Double = 0, originalStillInPhotos: Bool = false) -> LibraryEntry {
        var s = Fixtures.sidecar(itemID: UUID(uuidString: "00000000-0000-4000-8000-00000000000\(n)")!,
                                 captureDate: Fixtures.captureDate - daysAgo * day,
                                 renditions: [Fixtures.rendition(masterSize: masterSize)])
        s.photosLocalIdentifier = photosID
        s.albums = albums
        return .converted(s, originalStillInPhotos: originalStillInPhotos)
    }

    func testNewestSortsByDateThenUndatedThenID() {
        let undated = LibraryEntry.inPhotos(PhotoRef(localIdentifier: "U", captureDate: nil, durationSeconds: 1))
        let entries = [photo("old", daysAgo: 5), undated, photo("new", daysAgo: 0), photo("mid", daysAgo: 2)]
        XCTAssertEqual(LibraryArrange.arrange(entries, sort: .newest, album: nil).map(\.id),
                       ["photos:new", "photos:mid", "photos:old", "photos:U"])
    }

    func testLargestPutsBiggestFirstUnknownLastAndTiesByNewest() {
        let five = photo("five", daysAgo: 1, size: 5)
        let unknown = photo("unknown", daysAgo: 0)
        let nineOld = photo("nineOld", daysAgo: 3, size: 9)
        let nineNew = photo("nineNew", daysAgo: 1, size: 9)
        let arranged = LibraryArrange.arrange([five, unknown, nineOld, nineNew], sort: .largest, album: nil)
        XCTAssertEqual(arranged.map(\.id), ["photos:nineNew", "photos:nineOld", "photos:five", "photos:unknown"])
    }

    func testLargestUsesTheSumOfRenditionsForConvertedEntries() {
        let big = converted(1, photosID: nil, masterSize: 50)
        let small = photo("small", size: 10)
        XCTAssertEqual(LibraryArrange.arrange([small, big], sort: .largest, album: nil), [big, small])
    }

    func testLargestFallsBackToIDForFullTies() {
        let a = photo("A", size: 4), b = photo("B", size: 4)
        XCTAssertEqual(LibraryArrange.arrange([b, a], sort: .largest, album: nil), [a, b])
    }

    func testAlbumKeepsMembersAndEntriesWhoseSidecarListsTheTitle() {
        let member = photo("A")
        let outsider = photo("B")
        let byTitle = converted(1, photosID: "GONE", albums: ["Trip"])
        let byIdentifier = converted(2, photosID: "A2")
        let otherAlbum = converted(3, photosID: "Z", albums: ["Work"])
        let noAlbums = converted(4, photosID: nil)
        let scope = AlbumScope(title: "Trip", photoIdentifiers: ["A", "A2"])
        let arranged = LibraryArrange.arrange([member, outsider, byTitle, byIdentifier, otherAlbum, noAlbums],
                                              sort: .newest, album: scope)
        XCTAssertEqual(Set(arranged.map(\.id)), Set([member, byTitle, byIdentifier].map(\.id)))
    }

    func testTheTitleCountsOnlyOnceTheOriginalIsGone() {
        let scope = AlbumScope(title: "Trip", photoIdentifiers: ["IN"])
        let removedFromAlbumSince = converted(1, photosID: "OUT", albums: ["Trip"], originalStillInPhotos: true)
        let sameTitleElsewhere = converted(2, photosID: "ELSEWHERE", albums: ["Trip"], originalStillInPhotos: true)
        let stillMember = converted(3, photosID: "IN", albums: ["Trip"], originalStillInPhotos: true)
        let originalGone = converted(4, photosID: "OUT", albums: ["Trip"], originalStillInPhotos: false)
        let arranged = LibraryArrange.arrange([removedFromAlbumSince, sameTitleElsewhere, stillMember, originalGone],
                                              sort: .newest, album: scope)
        XCTAssertEqual(Set(arranged.map(\.id)), Set([stillMember, originalGone].map(\.id)))
    }

    func testAnInPhotosEntryIsNotKeptByTitleAlone() {
        let scope = AlbumScope(title: "Trip", photoIdentifiers: [])
        XCTAssertEqual(LibraryArrange.arrange([photo("A")], sort: .newest, album: scope), [])
    }

    func testAlbumAndSortCombine() {
        let scope = AlbumScope(title: "Trip", photoIdentifiers: ["A", "B"])
        let arranged = LibraryArrange.arrange([photo("A", size: 1), photo("B", size: 2), photo("C", size: 3)],
                                              sort: .largest, album: scope)
        XCTAssertEqual(arranged.map(\.id), ["photos:B", "photos:A"])
    }

    func testEmptyInput() {
        XCTAssertEqual(LibraryArrange.arrange([], sort: .largest, album: nil), [])
        XCTAssertEqual(LibrarySort.allCases.count, 2)
    }
}
