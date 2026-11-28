import XCTest
import GalleryCore

final class VaultLayoutTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/tmp/Documents/Vault", isDirectory: true)
    private var layout: VaultLayout { VaultLayout(root: root) }
    private let id = Fixtures.itemID

    func testFolderIsYearThenYearMonth() {
        XCTAssertEqual(layout.folder(for: Fixtures.captureDate).path,
                       root.appendingPathComponent("2026/2026-06").path)
    }

    func testFolderUsesUTCAroundMonthBoundaries() {
        let lastSecond = ISO8601DateFormatter().date(from: "2026-12-31T23:59:59Z")!
        let firstSecond = ISO8601DateFormatter().date(from: "2027-01-01T00:00:00Z")!
        XCTAssertEqual(layout.folder(for: lastSecond).path,
                       root.appendingPathComponent("2026/2026-12").path)
        XCTAssertEqual(layout.folder(for: firstSecond).path,
                       root.appendingPathComponent("2027/2027-01").path)
    }

    func testUndatedItemsGoToUndatedFolder() {
        XCTAssertEqual(layout.folder(for: nil).lastPathComponent, "undated")
        XCTAssertEqual(layout.folder(for: nil).deletingLastPathComponent().path, root.path)
    }

    func testBaseNameAppendsEightHexCharsOfTheItemID() {
        XCTAssertEqual(layout.baseName(originalFilename: "IMG_1188.MOV", itemID: id),
                       "IMG_1188-3f2a9c1e")
    }

    func testBaseNameReplacesCharactersOutsideTheAllowedSet() {
        XCTAssertEqual(layout.baseName(originalFilename: "a/b:c?.mov", itemID: id), "a_b_c_-3f2a9c1e")
        XCTAssertEqual(layout.baseName(originalFilename: "my clip-1.v2.mov", itemID: id),
                       "my clip-1.v2-3f2a9c1e")
    }

    func testBaseNameReplacesEachNonAsciiCharacterOnce() {
        XCTAssertEqual(layout.baseName(originalFilename: "假期.mov", itemID: id), "__-3f2a9c1e")
    }

    func testBaseNameCapsTheStemAtSixtyCharacters() {
        let name = layout.baseName(originalFilename: String(repeating: "x", count: 100) + ".mov",
                                   itemID: id)
        XCTAssertEqual(name, String(repeating: "x", count: 60) + "-3f2a9c1e")
    }

    func testBaseNameNeverStartsWithADot() {
        XCTAssertFalse(layout.baseName(originalFilename: ".hidden.mov", itemID: id).hasPrefix("."))
        XCTAssertFalse(layout.baseName(originalFilename: "", itemID: id).hasPrefix("."))
    }

    func testSidecarAndMasterURLsShareTheItemFolder() {
        let s = Fixtures.sidecar()
        let folder = root.appendingPathComponent("2026/2026-06")
        XCTAssertEqual(layout.sidecarURL(for: s).path,
                       folder.appendingPathComponent("IMG_1188-3f2a9c1e.json").path)
        XCTAssertEqual(layout.masterURL(for: s, role: .original, fileExtension: "mp4").lastPathComponent,
                       "IMG_1188-3f2a9c1e.mp4")
        XCTAssertEqual(layout.masterURL(for: s, role: .edited, fileExtension: "mp4").lastPathComponent,
                       "IMG_1188-3f2a9c1e.edited.mp4")
        XCTAssertEqual(layout.masterURL(for: s, role: .original, fileExtension: "mp4")
                        .deletingLastPathComponent().path, folder.path)
    }

    func testMasterNamedInASidecarLivesBesideIt() {
        XCTAssertEqual(layout.masterURL(named: "IMG_1188-3f2a9c1e.mp4",
                                        besideSidecarAt: "2026/2026-06/IMG_1188-3f2a9c1e.json")?.path,
                       root.appendingPathComponent("2026/2026-06/IMG_1188-3f2a9c1e.mp4").path)
    }

    func testMasterNameCannotReachOutsideItsFolder() {
        for name in ["", ".", "..", "../x.mp4", "a/b.mp4"] {
            XCTAssertNil(layout.masterURL(named: name, besideSidecarAt: "2026/2026-06/a.json"), name)
        }
    }

    func testUndatedSidecarLivesInUndated() {
        let s = Fixtures.sidecar(captureDate: nil)
        XCTAssertEqual(layout.sidecarURL(for: s).deletingLastPathComponent().lastPathComponent, "undated")
    }
}
