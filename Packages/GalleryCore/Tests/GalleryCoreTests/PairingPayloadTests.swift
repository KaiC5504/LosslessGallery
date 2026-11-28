import XCTest
import GalleryCore

final class PairingPayloadTests: XCTestCase {
    private let fp = "79db902936ec813bcc80d452f3b8d7c77197f05a6979917ba4cf19437b61d2e1"
    private let code = "0123456789abcdef0123456789abcdef"

    private func json(v: String = "1", host: String = "\"192.168.1.20\"", port: String = "47815",
                      fp: String? = nil, code: String? = nil, name: String = "\"OFFICE-PC\"") -> Data {
        Data("""
            {"v":\(v),"host":\(host),"port":\(port),"fp":"\(fp ?? self.fp)","code":"\(code ?? self.code)",\
            "name":\(name)}
            """.utf8)
    }

    func testDecodesTheSample() throws {
        let payload = try PairingPayload(json: json())
        XCTAssertEqual(payload.endpoint, LocalEndpoint(host: "192.168.1.20", port: 47815))
        XCTAssertEqual(payload.fingerprint, fp)
        XCTAssertEqual(payload.code, code)
        XCTAssertEqual(payload.name, "OFFICE-PC")
    }

    func testRejectsVersion2() {
        XCTAssertThrowsError(try PairingPayload(json: json(v: "2"))) { error in
            XCTAssertEqual(error as? PairingPayloadError, .unsupportedVersion)
        }
    }

    func testRejectsA63CharacterFingerprint() {
        XCTAssertThrowsError(try PairingPayload(json: json(fp: String(fp.dropLast())))) { error in
            XCTAssertEqual(error as? PairingPayloadError, .notAPairingCode)
        }
    }

    func testRejectsAPublicHost() {
        XCTAssertThrowsError(try PairingPayload(json: json(host: "\"8.8.8.8\""))) { error in
            XCTAssertEqual(error as? PairingPayloadError, .notLocal)
        }
        XCTAssertThrowsError(try PairingPayload(json: json(host: "\"pc.local\""))) { error in
            XCTAssertEqual(error as? PairingPayloadError, .notLocal)
        }
    }

    func testFingerprintIsLowercased() throws {
        XCTAssertEqual(try PairingPayload(json: json(fp: fp.uppercased())).fingerprint, fp)
    }

    func testRejectsOtherDamage() {
        let damaged: [Data] = [
            Data("https://example.com".utf8),
            Data("{}".utf8),
            Data("[1]".utf8),
            json(fp: String(repeating: "g", count: 64)),
            json(code: String(code.dropLast())),
            json(code: code + "0"),
            json(code: String(repeating: "z", count: 32)),
            json(port: "0"),
            json(port: "65536"),
            json(port: "\"47815\""),
            json(name: "\"\""),
            json(name: "\"   \""),
            json(name: "\"PC\\nTWO\""),
            json(name: "\"\(String(repeating: "x", count: 129))\""),
            json(v: "\"1\""),
        ]
        for data in damaged {
            XCTAssertThrowsError(try PairingPayload(json: data), String(decoding: data, as: UTF8.self))
        }
    }

    func testNameIsTrimmed() throws {
        XCTAssertEqual(try PairingPayload(json: json(name: "\"  OFFICE-PC \"")).name, "OFFICE-PC")
    }

    func testDescriptionsNeverShowTheCodeOrFingerprint() throws {
        let payload = try PairingPayload(json: json())
        var dumped = ""
        dump(payload, to: &dumped)
        for text in [String(describing: payload), String(reflecting: payload), "\(payload)", dumped] {
            XCTAssertFalse(text.contains(code), text)
            XCTAssertFalse(text.contains(fp), text)
        }
    }
}
