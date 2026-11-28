import XCTest
import GalleryCore

final class SidecarCodecTests: XCTestCase {
    func testRoundTripPreservesEverything() throws {
        let original = Fixtures.sidecar(renditions: [
            Fixtures.rendition(role: .original),
            Fixtures.rendition(role: .edited, masterFilename: "IMG_1188-3f2a9c1e.edited.mp4",
                               verification: nil),
        ])
        let decoded = try SidecarCodec.decode(try SidecarCodec.encode(original))
        XCTAssertEqual(decoded, original)
    }

    func testRoundTripWithOptionalFieldsAbsent() throws {
        var bare = Fixtures.sidecar(captureDate: nil)
        bare.photosLocalIdentifier = nil
        bare.latitude = nil
        bare.longitude = nil
        bare.cameraMake = nil
        bare.cameraModel = nil
        let decoded = try SidecarCodec.decode(try SidecarCodec.encode(bare))
        XCTAssertEqual(decoded, bare)
    }

    func testOutputIsPrettyPrintedWithSortedKeysAndIsoDates() throws {
        let json = try XCTUnwrap(String(data: SidecarCodec.encode(Fixtures.sidecar()), encoding: .utf8))
        XCTAssertTrue(json.contains("\n  \"captureDate\" : \"2026-06-27T12:26:44Z\""), json)
        let keys = ["cameraMake", "captureDate", "isFavorite", "itemID", "mediaKind", "renditions",
                    "schemaVersion"]
        let positions = try keys.map { try XCTUnwrap(json.range(of: "\"\($0)\"")?.lowerBound) }
        XCTAssertEqual(positions, positions.sorted())
    }

    func testNewerSchemaThrowsUnsupportedSchema() throws {
        var future = Fixtures.sidecar()
        future.schemaVersion = 2
        let data = try SidecarCodec.encode(future)
        XCTAssertThrowsError(try SidecarCodec.decode(data)) { error in
            XCTAssertEqual(error as? SidecarCodecError, .unsupportedSchema(2))
        }
    }

    func testNewerSchemaIsReportedEvenWhenTheShapeChanged() {
        let data = Data(#"{"schemaVersion": 7, "somethingNew": [1, 2, 3]}"#.utf8)
        XCTAssertThrowsError(try SidecarCodec.decode(data)) { error in
            XCTAssertEqual(error as? SidecarCodecError, .unsupportedSchema(7))
        }
    }

    func testGarbageThrows() {
        XCTAssertThrowsError(try SidecarCodec.decode(Data("not json".utf8)))
    }

    private let preRoundTwoJSON = """
        {
          "schemaVersion": 1,
          "itemID": "3F2A9C1E-0000-4000-8000-000000000001",
          "originalFilename": "IMG_1188.MOV",
          "isFavorite": false,
          "mediaKind": "video",
          "renditions": [
            {
              "role": "original",
              "masterFilename": "IMG_1188-3f2a9c1e.mp4",
              "level": "looksIdentical",
              "codec": "av1",
              "originalSize": 4000,
              "masterSize": 1000,
              "originalSHA256": "ab",
              "masterSHA256": "cd",
              "pixelWidth": 1920,
              "pixelHeight": 1080,
              "durationSeconds": 60.5,
              "frameCount": 1800
            }
          ]
        }
        """

    func testSidecarWrittenBeforeAlbumsAndTrashStillDecodes() throws {
        let decoded = try SidecarCodec.decode(Data(preRoundTwoJSON.utf8))
        XCTAssertNil(decoded.albums)
        XCTAssertNil(decoded.trashedAt)
        XCTAssertNil(decoded.renditions[0].originalBackup)
        XCTAssertEqual(decoded.originalFilename, "IMG_1188.MOV")
    }

    func testAlbumsTrashAndBackupRoundTrip() throws {
        let backedUpAt = Fixtures.captureDate.addingTimeInterval(9_000)
        var rendition = Fixtures.rendition()
        rendition.originalBackup = OriginalBackup(pcName: "OFFICE-PC", sha256: String(repeating: "ef", count: 32),
                                                  backedUpAt: backedUpAt)
        var sidecar = Fixtures.sidecar(renditions: [rendition])
        sidecar.albums = ["Trip", "Family"]
        sidecar.trashedAt = Fixtures.captureDate.addingTimeInterval(86_400)

        let decoded = try SidecarCodec.decode(try SidecarCodec.encode(sidecar))
        XCTAssertEqual(decoded, sidecar)
        XCTAssertEqual(decoded.albums, ["Trip", "Family"])
        XCTAssertEqual(decoded.renditions[0].originalBackup?.backedUpAt, backedUpAt)
    }

    func testUnsetNewFieldsAreNotWritten() throws {
        let json = try XCTUnwrap(String(data: SidecarCodec.encode(Fixtures.sidecar()), encoding: .utf8))
        XCTAssertFalse(json.contains("albums"), json)
        XCTAssertFalse(json.contains("trashedAt"), json)
        XCTAssertFalse(json.contains("originalBackup"), json)
    }

    func testExistingInitialiserCallsKeepCompiling() {
        let rendition = Rendition(role: .original, masterFilename: "a.mp4", level: .exact, codec: "hevc",
                                  originalSize: 1, masterSize: 1, originalSHA256: "a", masterSHA256: "a",
                                  pixelWidth: 1, pixelHeight: 1, durationSeconds: 1, frameCount: 1,
                                  originalDeletedAt: nil, verification: nil)
        let sidecar = Sidecar(itemID: Fixtures.itemID, originalFilename: "a.mov", mediaKind: .video,
                              renditions: [rendition])
        XCTAssertNil(sidecar.albums)
        XCTAssertNil(sidecar.trashedAt)
        XCTAssertNil(rendition.originalBackup)
    }
}
