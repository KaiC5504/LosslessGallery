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
}
