import XCTest
import GalleryCore

final class LocalEndpointTests: XCTestCase {
    func testAcceptsPrivateRangeLiterals() {
        for host in ["192.168.1.20", "10.0.0.5", "172.16.0.1", "169.254.10.1", "fe80::1", "fd12::1",
                     "172.31.255.254", "fc00::abcd"] {
            XCTAssertNotNil(LocalEndpoint(host: host, port: 47815), host)
        }
    }

    func testRejectsPublicLoopbackAndNames() {
        for host in ["172.32.0.1", "8.8.8.8", "127.0.0.1", "2001:4860::8888", "example.com", "pc.local",
                     "172.15.255.254", "0.0.0.0", "255.255.255.255", "::1", "::", "localhost", ""] {
            XCTAssertNil(LocalEndpoint(host: host, port: 47815), host)
        }
    }

    func testRejectsIPv4MappedAddresses() {
        for host in ["::ffff:8.8.8.8", "::ffff:808:808", "::ffff:192.168.1.20", "::ffff:c0a8:114"] {
            XCTAssertNil(LocalEndpoint(host: host, port: 47815), host)
        }
    }

    // Some parsers read these as other addresses (octal, shortened, hex), so none is accepted.
    func testRejectsAmbiguousIPv4Spellings() {
        for host in ["192.168.01.20", "10.1", "0x0a.0.0.1", "10.0.0.5.", " 10.0.0.5", "10.0.0.5 ",
                     "10.0.0.256", "10.0.0.-1", "10.0.0.+5", "１０.0.0.5"] {
            XCTAssertNil(LocalEndpoint(host: host, port: 47815), host)
        }
    }

    // The whole ranges, as the helper's is_private_address has them: on a /16 these are hosts.
    func testAcceptsEveryAddressInTheRangesIncludingDotZeroAndDot255() {
        for host in ["10.0.1.255", "10.0.1.0", "192.168.1.0", "192.168.1.255", "10.0.0.0", "10.255.255.255",
                     "172.16.0.0", "172.31.255.255", "169.254.0.0", "169.254.255.255"] {
            XCTAssertNotNil(LocalEndpoint(host: host, port: 47815), host)
        }
    }

    func testRejectsZonesBracketsAndMalformedIPv6() {
        for host in ["fe80::1%en0", "fe80::1%25en0", "[fe80::1]", "fe80:::1", "fe80::1::2", "fe80::12345",
                     "fe80:0:0:0:0:0:0:0:1", "fe80:0:0:0:0:0:1", "fe80::g", "fd12::1/64"] {
            XCTAssertNil(LocalEndpoint(host: host, port: 47815), host)
        }
    }

    func testRejectsPortZero() {
        XCTAssertNil(LocalEndpoint(host: "192.168.1.20", port: 0))
    }

    func testIPv6IsStoredInCanonicalForm() {
        XCTAssertEqual(LocalEndpoint(host: "FE80:0000:0000:0000:0000:0000:0000:0001", port: 1)?.host, "fe80::1")
        XCTAssertEqual(LocalEndpoint(host: "fd12:0:0:1:0:0:0:1", port: 1)?.host, "fd12:0:0:1::1")
        XCTAssertEqual(LocalEndpoint(host: "fd00:1:2:3:4:5:6:7", port: 1)?.host, "fd00:1:2:3:4:5:6:7")
    }

    func testURLBracketsIPv6AndKeepsThePort() {
        XCTAssertEqual(LocalEndpoint(host: "192.168.1.20", port: 47815)?.url(path: "/v1/status")?.absoluteString,
                       "https://192.168.1.20:47815/v1/status")
        XCTAssertEqual(LocalEndpoint(host: "fd12::1", port: 47815)?.url(path: "/v1/status")?.absoluteString,
                       "https://[fd12::1]:47815/v1/status")
        let id = "7B1E0000-0000-4000-8000-000000000001"
        XCTAssertEqual(LocalEndpoint(host: "10.0.0.5", port: 9)?
                        .url(path: "/v1/jobs/\(id)/source", query: "offset=4194304")?.absoluteString,
                       "https://10.0.0.5:9/v1/jobs/\(id)/source?offset=4194304")
    }

    func testURLRefusesPathsThatCouldChangeTheHost() {
        let endpoint = LocalEndpoint(host: "192.168.1.20", port: 47815)!
        for path in ["v1/status", "@8.8.8.8/v1", "/v1/../x", "//8.8.8.8/v1", "/v1/status#x", "/v1/a b",
                     "/v1/status?x=1", "/v1/\\x"] {
            XCTAssertNil(endpoint.url(path: path), path)
        }
        XCTAssertNil(endpoint.url(path: "/v1/status", query: "a=1&b=@8.8.8.8"))
    }

    func testCodableRoundTripAndDecodingRevalidates() throws {
        let endpoint = LocalEndpoint(host: "192.168.1.20", port: 47815)!
        let data = try JSONEncoder().encode(endpoint)
        XCTAssertEqual(try JSONDecoder().decode(LocalEndpoint.self, from: data), endpoint)

        let tampered = Data(#"{"host":"8.8.8.8","port":47815}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(LocalEndpoint.self, from: tampered))
        let named = Data(#"{"host":"pc.local","port":47815}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(LocalEndpoint.self, from: named))
    }
}
