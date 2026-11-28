import XCTest
import GalleryCore

final class HelperAPITests: XCTestCase {
    func testUploadPlan() {
        XCTAssertEqual(UploadPlan.nextRange(received: 0, total: 10, chunkSize: 4), 0..<4)
        XCTAssertEqual(UploadPlan.nextRange(received: 4, total: 10, chunkSize: 4), 4..<8)
        XCTAssertEqual(UploadPlan.nextRange(received: 8, total: 10, chunkSize: 4), 8..<10)
        XCTAssertNil(UploadPlan.nextRange(received: 10, total: 10, chunkSize: 4))
        XCTAssertNil(UploadPlan.nextRange(received: 11, total: 10, chunkSize: 4))
        XCTAssertNil(UploadPlan.nextRange(received: -1, total: 10, chunkSize: 4))
        XCTAssertNil(UploadPlan.nextRange(received: 0, total: 10, chunkSize: 0))
    }

    func testDecodesStatus() throws {
        let data = Data("""
            {"helper_version":"0.1.0","encoders":["av1_nvenc","libsvtav1"],"busy":false,"free_bytes":187598389248}
            """.utf8)
        let status = try HelperAPI.makeDecoder().decode(HelperStatus.self, from: data)
        XCTAssertEqual(status, HelperStatus(helperVersion: "0.1.0", encoders: ["av1_nvenc", "libsvtav1"],
                                            busy: false, freeBytes: 187_598_389_248))
    }

    func testDecodesADoneJob() throws {
        let data = Data("""
            {"state":"done","received":89397,"progress":1.0,"result_size":121420,"result_sha256":"2f51","encoder":"libsvtav1",\
            "quality":26,"met_target":true,"vmaf_mean":98.7851637,"vmaf_p1":96.247124,"error":null}
            """.utf8)
        let job = try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: data)
        XCTAssertEqual(job.state, "done")
        XCTAssertEqual(job.received, 89397)
        XCTAssertEqual(job.progress, 1.0)
        XCTAssertEqual(job.resultSize, 121420)
        XCTAssertEqual(job.resultSha256, "2f51")
        XCTAssertEqual(job.encoder, "libsvtav1")
        XCTAssertEqual(job.quality, 26)
        XCTAssertEqual(job.metTarget, true)
        XCTAssertEqual(job.vmafMean, 98.7851637)
        XCTAssertEqual(job.vmafP1, 96.247124)
        XCTAssertNil(job.error)
        XCTAssertTrue(job.isDone)
        XCTAssertFalse(job.isUnsupported)
    }

    func testDecodesAnEncodingJobWithNulls() throws {
        let data = Data("""
            {"state":"encoding","received":89397,"progress":0,"result_size":null,"result_sha256":null,"encoder":null,\
            "quality":null,"met_target":null,"vmaf_mean":null,"vmaf_p1":null,"error":null}
            """.utf8)
        let job = try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: data)
        XCTAssertEqual(job.state, "encoding")
        XCTAssertEqual(job.progress, 0)
        XCTAssertNil(job.resultSize)
        XCTAssertFalse(job.isFinished)
    }

    func testUnsupportedFailure() throws {
        let data = Data("""
            {"state":"failed","received":1,"progress":0.0,"result_size":null,"result_sha256":null,"encoder":null,\
            "quality":null,"met_target":null,"vmaf_mean":null,"vmaf_p1":null,"error":"unsupported: This video is vp9."}
            """.utf8)
        let job = try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: data)
        XCTAssertTrue(job.isUnsupported)
        XCTAssertTrue(job.isFinished)
    }

    func testRequestsAreSnakeCase() throws {
        let encoder = HelperAPI.makeEncoder()
        let pair = try JSONSerialization.jsonObject(
            with: encoder.encode(HelperAPI.PairRequest(code: "c", deviceName: "Kai's iPhone"))) as? [String: String]
        XCTAssertEqual(pair, ["code": "c", "device_name": "Kai's iPhone"])

        let id = UUID(uuidString: "7B1E0000-0000-4000-8000-000000000001")!
        let create = try JSONSerialization.jsonObject(
            with: encoder.encode(HelperAPI.CreateJobRequest(jobID: id, filename: "IMG_0001.MOV", size: 89397,
                                                            preset: "balanced"))) as? [String: Any]
        XCTAssertEqual(create?["job_id"] as? String, id.uuidString)
        XCTAssertEqual(create?["filename"] as? String, "IMG_0001.MOV")
        XCTAssertEqual((create?["size"] as? NSNumber)?.int64Value, 89397)
        XCTAssertEqual(create?["preset"] as? String, "balanced")
        XCTAssertEqual(create?.count, 4)

        let complete = try JSONSerialization.jsonObject(
            with: encoder.encode(HelperAPI.CompleteRequest(sha256: "ab"))) as? [String: String]
        XCTAssertEqual(complete, ["sha256": "ab"])
    }

    func testStatusFromBeforeBackupsStillDecodes() throws {
        let status = try HelperAPI.makeDecoder().decode(HelperStatus.self, from: Data("""
            {"helper_version":"0.1.0","encoders":["libsvtav1"],"busy":true,"free_bytes":5}
            """.utf8))
        XCTAssertNil(status.backupEnabled)
        XCTAssertNil(status.backupFreeBytes)
    }

    func testStatusDecodesBackupFields() throws {
        let status = try HelperAPI.makeDecoder().decode(HelperStatus.self, from: Data("""
            {"helper_version":"0.2.0","encoders":[],"busy":false,"free_bytes":5,\
            "backup_enabled":true,"backup_free_bytes":900000000000}
            """.utf8))
        XCTAssertEqual(status.backupEnabled, true)
        XCTAssertEqual(status.backupFreeBytes, 900_000_000_000)
        let off = try HelperAPI.makeDecoder().decode(HelperStatus.self, from: Data("""
            {"helper_version":"0.2.0","encoders":[],"busy":false,"free_bytes":5,\
            "backup_enabled":false,"backup_free_bytes":null}
            """.utf8))
        XCTAssertEqual(off.backupEnabled, false)
        XCTAssertNil(off.backupFreeBytes)
    }

    func testStatusInitialiserKeepsItsOldShape() {
        let status = HelperStatus(helperVersion: "1", encoders: [], busy: false, freeBytes: 1)
        XCTAssertNil(status.backupEnabled)
        let full = HelperStatus(helperVersion: "1", encoders: [], busy: false, freeBytes: 1,
                                backupEnabled: true, backupFreeBytes: 9)
        XCTAssertEqual(full.backupFreeBytes, 9)
    }

    func testJobStatusFromBeforeBackupsStillDecodes() throws {
        let job = try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: Data("""
            {"state":"done","received":1,"progress":1.0,"result_size":2,"result_sha256":"ab","encoder":"x",\
            "quality":26,"met_target":true,"vmaf_mean":98.0,"vmaf_p1":96.0,"error":null}
            """.utf8))
        XCTAssertNil(job.backup)
        XCTAssertNil(job.errorCode)
    }

    func testJobStatusDecodesBackupAndErrorCode() throws {
        let job = try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: Data("""
            {"state":"encoding","received":1,"progress":0.0,"result_size":null,"result_sha256":null,"encoder":null,\
            "quality":null,"met_target":null,"vmaf_mean":null,"vmaf_p1":null,"error":null,\
            "backup":{"relative_path":"2026/2026-06/IMG_0001.MOV","sha256":"ab12",\
            "backed_up_at":"2026-06-27T12:26:44+00:00"},"error_code":null}
            """.utf8))
        XCTAssertEqual(job.backup?.relativePath, "2026/2026-06/IMG_0001.MOV")
        XCTAssertEqual(job.backup?.sha256, "ab12")
        XCTAssertEqual(job.backup?.backedUpAt, Fixtures.captureDate)
        XCTAssertNil(job.errorCode)

        let failed = try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: Data("""
            {"state":"failed","received":1,"progress":0.0,"error":"The backup folder is full.",\
            "error_code":"backup_failed","backup":null}
            """.utf8))
        XCTAssertEqual(failed.errorCode, "backup_failed")
        XCTAssertNil(failed.backup)
        XCTAssertTrue(failed.isFinished)
        XCTAssertFalse(failed.isUnsupported)
    }

    func testUnsupportedIsRecognisedByCodeToo() throws {
        let job = try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: Data("""
            {"state":"failed","received":1,"progress":0.0,"error":"This video is vp9.","error_code":"unsupported"}
            """.utf8))
        XCTAssertTrue(job.isUnsupported)
    }

    func testBackupInfoReadsEveryIsoShapeTheHelperMightWrite() throws {
        let decoder = HelperAPI.makeDecoder()
        func date(_ text: String) throws -> Date {
            try decoder.decode(BackupInfo.self, from: Data(
                #"{"relative_path":"a/b.mov","sha256":"ab","backed_up_at":"\#(text)"}"#.utf8)).backedUpAt
        }
        let expected = Fixtures.captureDate
        XCTAssertEqual(try date("2026-06-27T12:26:44Z"), expected)
        XCTAssertEqual(try date("2026-06-27T12:26:44+00:00"), expected)
        XCTAssertEqual(try date("2026-06-27T20:26:44+08:00"), expected)
        XCTAssertEqual(try date("2026-06-27T12:26:44.250Z").timeIntervalSince(expected), 0.25, accuracy: 0.001)
        XCTAssertEqual(try date("2026-06-27T12:26:44.123456+00:00").timeIntervalSince(expected), 0.123456,
                       accuracy: 0.001)
        XCTAssertEqual(try date("2024-02-29T00:00:00Z"), Date(timeIntervalSince1970: 1_709_164_800))
    }

    func testBackupInfoRejectsMalformedDates() {
        let decoder = HelperAPI.makeDecoder()
        let bad = [
            "yesterday", "", "2026-06-27T12:26:44", "2026-06-27T12:26:44Zjunk", "2026-06-27T12:26:44Z extra",
            " 2026-06-27T12:26:44Z", "2026-02-30T12:00:00Z", "2025-02-29T12:00:00Z", "2026-13-01T00:00:00Z",
            "2026-00-10T00:00:00Z", "2026-06-27T12:26:44+99:99", "2026-06-27T12:26:44+08:60",
            "2026-06-27T24:00:00Z", "2026-06-27T12:60:00Z", "2026-06-27T12:00:60Z", "99999-01-01T00:00:00Z",
            "2026-06-27 12:26:44Z", "2026-06-27T12:26:44.Z", "2026-06-27T12:26:44+0800", "2026-06-27T12:26Z",
            "2026-06-27T12:26:44z",
        ]
        for text in bad {
            let json = #"{"relative_path":"a","sha256":"ab","backed_up_at":"\#(text)"}"#
            XCTAssertThrowsError(try decoder.decode(BackupInfo.self, from: Data(json.utf8)), text)
        }
    }

    func testAMalformedBackupDoesNotBreakTheRestOfTheJobStatus() throws {
        let bad = [
            #"{"relative_path":"a","sha256":"ab","backed_up_at":"yesterday"}"#,
            #"{"relative_path":"a"}"#,
            #""not an object""#,
            "42",
        ]
        for backup in bad {
            let job = try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: Data("""
                {"state":"done","received":9,"progress":1.0,"result_size":2,"result_sha256":"ab","encoder":"x",\
                "error":null,"backup":\(backup),"error_code":null}
                """.utf8))
            XCTAssertNil(job.backup, backup)
            XCTAssertEqual(job.state, "done")
            XCTAssertEqual(job.received, 9)
            XCTAssertEqual(job.resultSize, 2)
        }
    }

    func testBackupInfoRoundTripsAsIsoText() throws {
        let info = BackupInfo(relativePath: "2026/2026-06/a.mov", sha256: "ab", backedUpAt: Fixtures.captureDate)
        let data = try HelperAPI.makeEncoder().encode(info)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["relative_path"] as? String, "2026/2026-06/a.mov")
        XCTAssertEqual((object["backed_up_at"] as? String)?.hasPrefix("2026-06-27T12:26:44"), true)
        XCTAssertEqual(try HelperAPI.makeDecoder().decode(BackupInfo.self, from: data), info)
    }

    func testCreateJobCarriesCaptureDateAsIsoTextAndAlbums() throws {
        let id = UUID(uuidString: "7B1E0000-0000-4000-8000-000000000001")!
        let request = HelperAPI.CreateJobRequest(jobID: id, filename: "IMG_0001.MOV", size: 5, preset: "balanced",
                                                 captureDate: Fixtures.captureDate, albums: ["Trip", "Family"])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: HelperAPI.makeEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(object["capture_date"] as? String, "2026-06-27T12:26:44Z")
        XCTAssertEqual(object["albums"] as? [String], ["Trip", "Family"])
        XCTAssertEqual(object["job_id"] as? String, id.uuidString)
        XCTAssertEqual(object.count, 6)
    }

    func testCreateJobOmitsWhatItDoesNotHave() throws {
        let id = UUID(uuidString: "7B1E0000-0000-4000-8000-000000000001")!
        let request = HelperAPI.CreateJobRequest(jobID: id, filename: "a.MOV", size: 5, preset: "balanced",
                                                 captureDate: nil, albums: nil)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: HelperAPI.makeEncoder().encode(request)) as? [String: Any])
        XCTAssertNil(object["capture_date"])
        XCTAssertNil(object["albums"])
    }

    func testOtherDatesAreStillEncodedTheOldWay() throws {
        struct Stamp: Encodable { var madeAt: Date }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: HelperAPI.makeEncoder().encode(Stamp(madeAt: Date(timeIntervalSinceReferenceDate: 5)))) as? [String: Any])
        XCTAssertEqual((object["made_at"] as? NSNumber)?.doubleValue, 5)
    }

    func testDecodesPairAndReceivedReplies() throws {
        let decoder = HelperAPI.makeDecoder()
        let pair = try decoder.decode(HelperAPI.PairReply.self, from: Data("""
            {"token":"abc","helper_name":"OFFICE-PC","helper_version":"0.1.0"}
            """.utf8))
        XCTAssertEqual(pair.token, "abc")
        XCTAssertEqual(pair.helperName, "OFFICE-PC")
        XCTAssertEqual(pair.helperVersion, "0.1.0")
        XCTAssertEqual(try decoder.decode(HelperAPI.ReceivedReply.self, from: Data(#"{"received":44698}"#.utf8)).received,
                       44698)
    }

    private func body(_ text: String) -> Data { Data(text.utf8) }

    func testStatusCodeMapping() {
        let notPaired = body(#"{"error":"This device is not paired with the helper."}"#)
        for route in HelperAPI.Route.allCases {
            XCTAssertEqual(HelperAPI.error(for: route, status: 401, body: notPaired), .unauthorized, "\(route)")
        }
        let badCode = body(#"{"error":"That pairing code is wrong, used or expired."}"#)
        XCTAssertEqual(HelperAPI.error(for: .pair, status: 403, body: badCode), .pairingRefused)
        XCTAssertEqual(HelperAPI.error(for: .status, status: 403,
                                       body: body(#"{"error":"The helper only answers devices on your own network."}"#)),
                       .server("The helper only answers devices on your own network."))

        let noJob = body(#"{"error":"The helper has no such job."}"#)
        for route in [HelperAPI.Route.upload, .complete, .jobStatus, .result, .deleteJob] {
            XCTAssertEqual(HelperAPI.error(for: route, status: 404, body: noJob), .unknownJob, "\(route)")
        }
        XCTAssertEqual(HelperAPI.error(for: .status, status: 404, body: body(#"{"error":"There is nothing at this address."}"#)),
                       .server("There is nothing at this address."))

        let offset = body(#"{"error":"The offset is not where the helper's copy ends.","received":44698}"#)
        XCTAssertEqual(HelperAPI.error(for: .upload, status: 409, body: offset), .conflict(received: 44698))
        let hash = body(#"{"error":"The received video does not match its hash. Send it again.","received":0}"#)
        XCTAssertEqual(HelperAPI.error(for: .complete, status: 409, body: hash), .conflict(received: 0))

        XCTAssertEqual(HelperAPI.error(for: .result, status: 409, body: body(#"{"error":"The converted video is not ready."}"#)),
                       .notReady)
        // A 409 without "received" must never be read as an offset.
        XCTAssertEqual(HelperAPI.error(for: .createJob, status: 409, body: body(#"{"error":"This job id is already in use."}"#)),
                       .server("This job id is already in use."))
        XCTAssertEqual(HelperAPI.error(for: .createJob, status: 409,
                                       body: body(#"{"error":"This job id was already used for a different video.","received":5}"#)),
                       .server("This job id was already used for a different video."))
        XCTAssertEqual(HelperAPI.error(for: .upload, status: 409, body: body(#"{"error":"Odd."}"#)), .server("Odd."))
        XCTAssertEqual(HelperAPI.error(for: .upload, status: 409, body: body(#"{"received":-1}"#)),
                       .server("The helper answered with status 409."))

        XCTAssertEqual(HelperAPI.error(for: .createJob, status: 507,
                                       body: body(#"{"error":"There is not enough free space on this PC to convert this video."}"#)),
                       .pcOutOfSpace)
        XCTAssertEqual(HelperAPI.error(for: .result, status: 416, body: Data()), .badRange)
        XCTAssertEqual(HelperAPI.error(for: .status, status: 500, body: body("<html>")),
                       .server("The helper answered with status 500."))
        XCTAssertEqual(HelperAPI.error(for: .status, status: 302, body: Data()),
                       .server("The helper answered with status 302."))
    }

    func testServerMessagesAreShortenedAndFlattened() {
        let long = String(repeating: "a", count: 1000)
        guard case .server(let message) = HelperAPI.error(for: .status, status: 400,
                                                          body: body("{\"error\":\"\(long)\\nmore\"}")) else {
            return XCTFail("expected .server")
        }
        XCTAssertLessThanOrEqual(message.count, 301)
        XCTAssertFalse(message.contains("\n"))
    }

    func testErrorWording() {
        XCTAssertEqual(HelperError.unreachable.message(pcName: "OFFICE-PC", block: nil),
                       "Can't reach OFFICE-PC. Check that it is on, that the helper is running and that this iPhone "
                       + "is on the same Wi-Fi. If the PC's address changed, tap Forget this PC in Settings, "
                       + "then pair again.")
        XCTAssertEqual(HelperError.untrusted.message(pcName: "OFFICE-PC", block: nil),
                       "This is not the PC you paired with. If its address changed or you set up the helper again, "
                       + "tap Forget this PC in Settings, then pair again.")
        XCTAssertEqual(HelperError.server("Odd.").message(pcName: "OFFICE-PC"), "OFFICE-PC said: Odd.")
        XCTAssertTrue(HelperError.unreachable.isTransient)
        XCTAssertFalse(HelperError.untrusted.isTransient)
        XCTAssertFalse(HelperError.conflict(received: 0).isTransient)
    }

    func testAdviceNeverAsksForWhatTheAppCannotDo() {
        for error in [HelperError.unreachable, .untrusted, .unauthorized] {
            let text = error.message(pcName: "OFFICE-PC", block: nil)
            XCTAssertFalse(text.lowercased().contains("scan"), text)
            XCTAssertTrue(text.contains("Forget this PC"), text)
        }
        let refused = HelperError.pairingRefused.pairingMessage(pcName: "OFFICE-PC", block: nil)
        XCTAssertFalse(refused.contains("`"), refused)
        XCTAssertTrue(refused.contains("lgallery-helper pair"), refused)
    }

    func testABlockedLinkNamesTheSettingToChange() {
        let lowData = HelperError.unreachable.message(pcName: "OFFICE-PC", block: .lowDataMode)
        XCTAssertTrue(lowData.contains("Low Data Mode"), lowData)
        XCTAssertTrue(lowData.contains("Settings > Wi-Fi"), lowData)
        let denied = HelperError.unreachable.message(pcName: "OFFICE-PC", block: .localNetworkDenied)
        XCTAssertTrue(denied.contains("Settings > Privacy & Security > Local Network"), denied)
        XCTAssertNotEqual(lowData, denied)
        // A block says nothing about other errors.
        XCTAssertEqual(HelperError.unauthorized.message(pcName: "OFFICE-PC", block: .lowDataMode),
                       HelperError.unauthorized.message(pcName: "OFFICE-PC", block: nil))
    }

    func testMessagesReadTheLatestBlock() {
        defer { LinkBlock.current = nil }
        LinkBlock.current = .lowDataMode
        XCTAssertEqual(HelperError.unreachable.message(pcName: "OFFICE-PC"),
                       HelperError.unreachable.message(pcName: "OFFICE-PC", block: .lowDataMode))
        XCTAssertEqual(HelperError.unreachable.pairingMessage(pcName: "OFFICE-PC"),
                       HelperError.unreachable.pairingMessage(pcName: "OFFICE-PC", block: .lowDataMode))
        LinkBlock.current = nil
        XCTAssertEqual(HelperError.unreachable.message(pcName: "OFFICE-PC"),
                       HelperError.unreachable.message(pcName: "OFFICE-PC", block: nil))
    }

    func testPairingWordingNamesWhatTheOwnerCanDo() {
        let unreachable = HelperError.unreachable.pairingMessage(pcName: "OFFICE-PC", block: nil)
        for part in ["Allow", "Settings > Privacy & Security > Local Network", "same Wi-Fi", "helper is running",
                     "Try Again"] {
            XCTAssertTrue(unreachable.contains(part), part)
        }
        XCTAssertFalse(unreachable.contains("Forget this PC"), unreachable)
        let denied = HelperError.unreachable.pairingMessage(pcName: "OFFICE-PC", block: .localNetworkDenied)
        XCTAssertTrue(denied.contains("Local Network"), denied)
        XCTAssertNotEqual(denied, unreachable)
        XCTAssertTrue(HelperError.unreachable.pairingMessage(pcName: "OFFICE-PC", block: .lowDataMode)
            .contains("Low Data Mode"))
        let untrusted = HelperError.untrusted.pairingMessage(pcName: "OFFICE-PC", block: nil)
        XCTAssertFalse(untrusted.contains("Forget this PC"), untrusted)
        XCTAssertEqual(HelperError.server("Odd.").pairingMessage(pcName: "OFFICE-PC", block: nil), "OFFICE-PC said: Odd.")
    }

    func testOnlyARefusedCodeRulesOutTryingAgain() {
        XCTAssertFalse(HelperError.pairingRefused.allowsPairingRetry)
        for error in [HelperError.unreachable, .untrusted, .server("Odd."), .unauthorized] {
            XCTAssertTrue(error.allowsPairingRetry, "\(error)")
        }
    }

    private func jobStatus(_ fields: String) throws -> RemoteJobStatus {
        try HelperAPI.makeDecoder().decode(RemoteJobStatus.self, from: Data("""
            {"state":"done","progress":1.0,"result_sha256":"ab",\(fields)}
            """.utf8))
    }

    func testByteCountsOutsideTheSaneRangeAreRefused() throws {
        XCTAssertEqual(try jobStatus(#""received":0,"result_size":\#(HelperAPI.maxByteCount)"#).resultSize,
                       HelperAPI.maxByteCount)
        for fields in [#""received":1,"result_size":-1"#, #""received":1,"result_size":\#(HelperAPI.maxByteCount + 1)"#,
                       #""received":1,"result_size":9223372036854775807"#, #""received":-5,"result_size":2"#,
                       #""received":9223372036854775807,"result_size":2"#] {
            XCTAssertThrowsError(try jobStatus(fields), fields)
        }

        let decoder = HelperAPI.makeDecoder()
        XCTAssertThrowsError(try decoder.decode(HelperAPI.ReceivedReply.self, from: Data(#"{"received":-1}"#.utf8)))
        XCTAssertThrowsError(try decoder.decode(HelperAPI.ReceivedReply.self,
                                                from: Data(#"{"received":\#(HelperAPI.maxByteCount + 1)}"#.utf8)))
        XCTAssertEqual(try decoder.decode(HelperAPI.ReceivedReply.self, from: Data(#"{"received":0}"#.utf8)).received, 0)

        for fields in [#""free_bytes":-1"#, #""free_bytes":5,"backup_free_bytes":-1"#,
                       #""free_bytes":\#(HelperAPI.maxByteCount + 1)"#] {
            let json = #"{"helper_version":"1","encoders":[],"busy":false,\#(fields)}"#
            XCTAssertThrowsError(try decoder.decode(HelperStatus.self, from: Data(json.utf8)), fields)
        }

        let tooFar = body(#"{"error":"Odd.","received":\#(HelperAPI.maxByteCount + 1)}"#)
        XCTAssertEqual(HelperAPI.error(for: .upload, status: 409, body: tooFar), .server("Odd."))
    }

    func testJobTextIsCappedWhenStored() throws {
        let long = String(repeating: "x", count: 5000)
        let job = try jobStatus(#""received":1,"result_size":2,"encoder":"\#(long)","error":"unsupported: \#(long)\nmore""#)
        XCTAssertEqual(job.encoder?.count, 64)
        XCTAssertLessThanOrEqual(job.error?.count ?? 0, 301)
        XCTAssertFalse(job.error?.contains("\n") ?? true)
        XCTAssertTrue(job.error?.hasPrefix("unsupported:") ?? false)
        XCTAssertEqual(try jobStatus(#""received":1,"encoder":"libsvtav1","error":"Short.""#).error, "Short.")
    }
}
