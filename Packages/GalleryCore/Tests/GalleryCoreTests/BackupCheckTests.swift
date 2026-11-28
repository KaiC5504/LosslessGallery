import XCTest
import GalleryCore

final class BackupCheckTests: XCTestCase {
    private let checksum = String(repeating: "ab", count: 32)
    private let now = Fixtures.captureDate.addingTimeInterval(7_200)

    private func status(backup: String?) throws -> RemoteJobStatus {
        try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: Data("""
            {"state":"done","received":1,"progress":1.0,"error":null,"backup":\(backup ?? "null")}
            """.utf8))
    }

    private func backupJSON(sha256: String, at: String = "2026-06-27T12:26:44Z") -> String {
        let escaped = sha256.replacingOccurrences(of: "\n", with: "\\n")
        return #"{"relative_path":"2026/2026-06/a.mov","sha256":"\#(escaped)","backed_up_at":"\#(at)"}"#
    }

    func testNoBackupGivesNoRecord() throws {
        XCTAssertNil(BackupCheck.record(for: try status(backup: nil), originalSHA256: checksum, pcName: "PC", now: now))
    }

    func testDifferentChecksumGivesNoRecord() throws {
        let other = String(repeating: "cd", count: 32)
        XCTAssertNil(BackupCheck.record(for: try status(backup: backupJSON(sha256: other)),
                                        originalSHA256: checksum, pcName: "PC", now: now))
    }

    func testMatchingChecksumGivesTheRecord() throws {
        let record = BackupCheck.record(for: try status(backup: backupJSON(sha256: checksum)),
                                        originalSHA256: checksum, pcName: "OFFICE-PC", now: now)
        XCTAssertEqual(record, OriginalBackup(pcName: "OFFICE-PC", sha256: checksum, backedUpAt: Fixtures.captureDate))
    }

    func testChecksumsAreComparedIgnoringCase() throws {
        let record = BackupCheck.record(for: try status(backup: backupJSON(sha256: checksum.uppercased())),
                                        originalSHA256: checksum, pcName: "PC", now: now)
        XCTAssertEqual(record?.sha256, checksum)
        let reversed = BackupCheck.record(for: try status(backup: backupJSON(sha256: checksum)),
                                          originalSHA256: checksum.uppercased(), pcName: "PC", now: now)
        XCTAssertEqual(reversed?.sha256, checksum)
    }

    func testChecksumsThatAreNotHashesNeverMatchEvenWhenEqual() throws {
        let short = String(repeating: "ab", count: 31)
        let long = String(repeating: "ab", count: 33)
        let leadingSpace = " " + checksum
        let trailingSpace = checksum + " "
        let trailingNewline = checksum + "\n"
        let nonHex = String(checksum.dropLast()) + "g"
        let nonASCII = String(checksum.dropLast()) + "é"
        let prefixed = "0x" + String(checksum.dropLast(2))
        let malformed: [String] = ["", " ", "   ", "ab", short, long, leadingSpace, trailingSpace,
                                   trailingNewline, nonHex, nonASCII, prefixed]
        for text in malformed {
            XCTAssertNil(BackupCheck.record(for: try status(backup: backupJSON(sha256: text)),
                                            originalSHA256: text, pcName: "PC", now: now), "\(text.debugDescription)")
        }
    }

    func testOnlyOneSideBeingMalformedGivesNoRecord() throws {
        XCTAssertNil(BackupCheck.record(for: try status(backup: backupJSON(sha256: checksum + " ")),
                                        originalSHA256: checksum, pcName: "PC", now: now))
        XCTAssertNil(BackupCheck.record(for: try status(backup: backupJSON(sha256: checksum)),
                                        originalSHA256: checksum + " ", pcName: "PC", now: now))
    }

    func testABackupDatedInTheFutureIsRecordedAsNow() throws {
        let record = BackupCheck.record(for: try status(backup: backupJSON(sha256: checksum, at: "2030-01-01T00:00:00Z")),
                                        originalSHA256: checksum, pcName: "PC", now: now)
        XCTAssertEqual(record?.backedUpAt, now)
    }
}
