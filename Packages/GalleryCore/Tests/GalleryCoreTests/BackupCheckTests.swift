import XCTest
import GalleryCore

final class BackupCheckTests: XCTestCase {
    private let hash = String(repeating: "ab", count: 32)
    private let now = Fixtures.captureDate.addingTimeInterval(7_200)

    private func status(backup: String?) throws -> RemoteJobStatus {
        try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: Data("""
            {"state":"done","received":1,"progress":1.0,"error":null,"backup":\(backup ?? "null")}
            """.utf8))
    }

    private func backupJSON(sha256: String, at: String = "2026-06-27T12:26:44Z") -> String {
        #"{"relative_path":"2026/2026-06/a.mov","sha256":"\#(sha256)","backed_up_at":"\#(at)"}"#
    }

    func testNoBackupGivesNoRecord() throws {
        XCTAssertNil(BackupCheck.record(for: try status(backup: nil), originalSHA256: hash, pcName: "PC", now: now))
    }

    func testDifferentChecksumGivesNoRecord() throws {
        let other = String(repeating: "cd", count: 32)
        XCTAssertNil(BackupCheck.record(for: try status(backup: backupJSON(sha256: other)),
                                        originalSHA256: hash, pcName: "PC", now: now))
    }

    func testMatchingChecksumGivesTheRecord() throws {
        let record = BackupCheck.record(for: try status(backup: backupJSON(sha256: hash)),
                                        originalSHA256: hash, pcName: "OFFICE-PC", now: now)
        XCTAssertEqual(record, OriginalBackup(pcName: "OFFICE-PC", sha256: hash, backedUpAt: Fixtures.captureDate))
    }

    func testChecksumsAreComparedIgnoringCase() throws {
        let record = BackupCheck.record(for: try status(backup: backupJSON(sha256: hash.uppercased())),
                                        originalSHA256: hash, pcName: "PC", now: now)
        XCTAssertEqual(record?.sha256, hash)
        let reversed = BackupCheck.record(for: try status(backup: backupJSON(sha256: hash)),
                                          originalSHA256: hash.uppercased(), pcName: "PC", now: now)
        XCTAssertEqual(reversed?.sha256, hash)
    }

    func testChecksumsThatAreNotHashesNeverMatchEvenWhenEqual() throws {
        let malformed = [
            "", " ", "   ", "ab", String(repeating: "ab", count: 31), String(repeating: "ab", count: 33),
            " " + hash, hash + " ", hash + "\\n",String(hash.dropLast()) + "g", String(hash.dropLast()) + "é",
            "0x" + String(hash.dropLast(2)),
        ]
        for text in malformed {
            XCTAssertNil(BackupCheck.record(for: try status(backup: backupJSON(sha256: text)),
                                            originalSHA256: text, pcName: "PC", now: now), "\(text.debugDescription)")
        }
    }

    func testOnlyOneSideBeingMalformedGivesNoRecord() throws {
        XCTAssertNil(BackupCheck.record(for: try status(backup: backupJSON(sha256: hash + " ")),
                                        originalSHA256: hash, pcName: "PC", now: now))
        XCTAssertNil(BackupCheck.record(for: try status(backup: backupJSON(sha256: hash)),
                                        originalSHA256: hash + " ", pcName: "PC", now: now))
    }

    func testABackupDatedInTheFutureIsRecordedAsNow() throws {
        let record = BackupCheck.record(for: try status(backup: backupJSON(sha256: hash, at: "2030-01-01T00:00:00Z")),
                                        originalSHA256: hash, pcName: "PC", now: now)
        XCTAssertEqual(record?.backedUpAt, now)
    }
}
