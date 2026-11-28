import Foundation
import GalleryCore

enum Fixtures {
    static let itemID = UUID(uuidString: "3F2A9C1E-0000-4000-8000-000000000001")!
    static let captureDate = ISO8601DateFormatter().date(from: "2026-06-27T12:26:44Z")!

    static func verification(passed: Bool = true) -> VerificationRecord {
        VerificationRecord(
            verifiedAt: captureDate.addingTimeInterval(3600),
            decodedFrameCount: 1800,
            frameCountMatches: true,
            timestampsMatch: true,
            audioIdentical: true,
            ssimMean: 0.9991,
            ssimWorst: 0.9874,
            ssimMeanThreshold: 0.995,
            ssimWorstThreshold: 0.98,
            helperVMAFMean: 97.5,
            helperVMAFWorst1Percent: 93.25,
            encoder: "av1_nvenc cq=30",
            passed: passed,
            failureReason: passed ? nil : "ssimWorst below threshold"
        )
    }

    static func rendition(
        role: RenditionRole = .original,
        masterFilename: String = "IMG_1188-3f2a9c1e.mp4",
        masterSize: Int64 = 1_000,
        verification: VerificationRecord? = Fixtures.verification()
    ) -> Rendition {
        Rendition(
            role: role,
            masterFilename: masterFilename,
            level: .looksIdentical,
            codec: "av1",
            originalSize: 4_000,
            masterSize: masterSize,
            originalSHA256: String(repeating: "ab", count: 32),
            masterSHA256: String(repeating: "cd", count: 32),
            pixelWidth: 1920,
            pixelHeight: 1080,
            durationSeconds: 60.5,
            frameCount: 1800,
            originalDeletedAt: captureDate.addingTimeInterval(7200),
            verification: verification
        )
    }

    static func sidecar(
        itemID: UUID = Fixtures.itemID,
        originalFilename: String = "IMG_1188.MOV",
        captureDate: Date? = Fixtures.captureDate,
        renditions: [Rendition]? = nil
    ) -> Sidecar {
        Sidecar(
            schemaVersion: Sidecar.currentSchema,
            itemID: itemID,
            photosLocalIdentifier: "A1B2C3D4-0000-0000-0000-000000000000/L0/001",
            originalFilename: originalFilename,
            captureDate: captureDate,
            latitude: 3.139,
            longitude: 101.6869,
            cameraMake: "Apple",
            cameraModel: "iPhone 15 Pro",
            isFavorite: true,
            mediaKind: .video,
            renditions: renditions ?? [rendition()]
        )
    }

    static func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("GalleryCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
