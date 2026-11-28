import XCTest
import GalleryCore

final class VaultScannerTests: XCTestCase {
    private var root: URL!
    private var layout: VaultLayout!

    override func setUpWithError() throws {
        root = try Fixtures.makeTempDirectory().appendingPathComponent("Vault", isDirectory: true)
        layout = VaultLayout(root: root)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    private func id(_ n: Int) -> UUID {
        let digits = String(n)
        return UUID(uuidString: "3F2A9C1E-0000-4000-8000-" + String(repeating: "0", count: 12 - digits.count) + digits)!
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url)
    }

    // `onDiskSize` returning nil leaves that master out of the vault.
    @discardableResult
    private func addItem(_ n: Int, filename: String, roles: [RenditionRole] = [.original],
                         recordedSize: Int64 = 100,
                         onDiskSize: (RenditionRole) -> Int? = { _ in 100 }) throws -> Sidecar {
        var sidecar = Fixtures.sidecar(itemID: id(n), originalFilename: filename, renditions: [])
        for role in roles {
            let url = layout.masterURL(for: sidecar, role: role, fileExtension: "mp4")
            sidecar.renditions.append(Fixtures.rendition(role: role, masterFilename: url.lastPathComponent,
                                                         masterSize: recordedSize))
            if let size = onDiskSize(role) {
                try write(Data(count: size), to: url)
            }
        }
        try write(try SidecarCodec.encode(sidecar), to: layout.sidecarURL(for: sidecar))
        return sidecar
    }

    func testEveryProblemLandsInItsOwnListAndNowhereElse() throws {
        let good = try addItem(1, filename: "good.MOV")
        let missingEdited = try addItem(2, filename: "missing.MOV", roles: [.original, .edited],
                                        onDiskSize: { $0 == .edited ? nil : 100 })
        let wrongSize = try addItem(3, filename: "wrong.MOV", onDiskSize: { _ in 99 })
        try write(Data("x".utf8), to: root.appendingPathComponent("2026/2026-06/stray.txt"))
        try write(Data("{ not json".utf8), to: root.appendingPathComponent("2026/2026-06/broken.json"))

        let report = try VaultScanner.scan(layout: layout)

        func path(_ s: Sidecar) -> String {
            "2026/2026-06/" + layout.sidecarURL(for: s).lastPathComponent
        }
        XCTAssertEqual(report.sidecars.map(\.relativePath), [good, missingEdited, wrongSize].map(path).sorted())
        XCTAssertEqual(report.sidecars.map(\.sidecar), [good, missingEdited, wrongSize])
        XCTAssertEqual(report.missingMasters, [path(missingEdited) + "#edited"])
        XCTAssertEqual(report.sizeMismatches, [path(wrongSize) + "#original"])
        XCTAssertEqual(report.orphanFiles, ["2026/2026-06/stray.txt"])
        XCTAssertEqual(report.unreadableSidecars, ["2026/2026-06/broken.json"])
    }

    func testHealthyVaultReportsNothing() throws {
        try addItem(1, filename: "a.MOV")
        try addItem(2, filename: "b.MOV", roles: [.original, .edited])

        let report = try VaultScanner.scan(layout: layout)

        XCTAssertEqual(report.sidecars.count, 2)
        XCTAssertTrue(report.missingMasters.isEmpty)
        XCTAssertTrue(report.sizeMismatches.isEmpty)
        XCTAssertTrue(report.orphanFiles.isEmpty)
        XCTAssertTrue(report.unreadableSidecars.isEmpty)
    }

    func testDSStoreAndSidecarsAreNeverOrphans() throws {
        try addItem(1, filename: "a.MOV")
        try write(Data("junk".utf8), to: root.appendingPathComponent(".DS_Store"))
        try write(Data("junk".utf8), to: root.appendingPathComponent("2026/2026-06/.DS_Store"))

        let report = try VaultScanner.scan(layout: layout)

        XCTAssertTrue(report.orphanFiles.isEmpty, "\(report.orphanFiles)")
    }

    func testUnreadableSidecarIsNotAnOrphanAndItsMasterIsNotCountedAsMissing() throws {
        var newer = Fixtures.sidecar(itemID: id(9), originalFilename: "future.MOV")
        newer.schemaVersion = Sidecar.currentSchema + 1
        try write(try SidecarCodec.encode(newer), to: layout.sidecarURL(for: newer))

        let report = try VaultScanner.scan(layout: layout)

        XCTAssertEqual(report.unreadableSidecars, ["2026/2026-06/future-3f2a9c1e.json"])
        XCTAssertTrue(report.sidecars.isEmpty)
        XCTAssertTrue(report.missingMasters.isEmpty)
    }

    func testUndatedItemsAreFound() throws {
        let sidecar = Fixtures.sidecar(itemID: id(1), originalFilename: "u.MOV", captureDate: nil)
        let master = layout.masterURL(for: sidecar, role: .original, fileExtension: "mp4")
        var withMaster = sidecar
        withMaster.renditions = [Fixtures.rendition(masterFilename: master.lastPathComponent, masterSize: 5)]
        try write(Data(count: 5), to: master)
        try write(try SidecarCodec.encode(withMaster), to: layout.sidecarURL(for: withMaster))

        let report = try VaultScanner.scan(layout: layout)

        XCTAssertEqual(report.sidecars.map(\.relativePath), ["undated/u-3f2a9c1e.json"])
        XCTAssertTrue(report.orphanFiles.isEmpty)
        XCTAssertTrue(report.missingMasters.isEmpty)
    }

    func testSidecarsMissingFromTheIndexAreOnlyTheOnesWithoutARow() throws {
        let indexed = try addItem(1, filename: "a.MOV")
        let rowless = try addItem(2, filename: "b.MOV")

        let report = try VaultScanner.scan(layout: layout)

        XCTAssertEqual(report.sidecars(missingFrom: [indexed.itemID]).map(\.sidecar), [rowless])
        XCTAssertTrue(report.sidecars(missingFrom: [indexed.itemID, rowless.itemID, id(7)]).isEmpty)
        XCTAssertEqual(report.sidecars(missingFrom: []).count, 2)
    }

    func testVaultThatDoesNotExistYetIsEmpty() throws {
        let report = try VaultScanner.scan(layout: layout)
        XCTAssertTrue(report.sidecars.isEmpty)
        XCTAssertTrue(report.orphanFiles.isEmpty)
    }
}
