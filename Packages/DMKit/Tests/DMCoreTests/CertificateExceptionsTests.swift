import DMCore
import XCTest

final class CertificateExceptionsTests: XCTestCase {
    func testOneSiteOneCertificateOneWeek() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var exceptions = CertificateExceptions()
        exceptions.allow(host: "192.168.1.1", port: 443, fingerprint: "AB12", now: now)
        XCTAssertTrue(exceptions.allows(host: "192.168.1.1", port: 443, fingerprint: "ab12", now: now))
        XCTAssertFalse(exceptions.allows(host: "192.168.1.1", port: 8443, fingerprint: "ab12", now: now), "another port")
        XCTAssertFalse(exceptions.allows(host: "192.168.1.2", port: 443, fingerprint: "ab12", now: now), "another device")
        XCTAssertFalse(exceptions.allows(host: "192.168.1.1", port: 443, fingerprint: "cd34", now: now), "another certificate")
        XCTAssertTrue(exceptions.allows(host: "192.168.1.1", port: 443, fingerprint: "ab12", now: now + 6 * 86400))
        XCTAssertFalse(exceptions.allows(host: "192.168.1.1", port: 443, fingerprint: "ab12", now: now + 7 * 86400))

        // The new certificate takes the old one's place.
        exceptions.allow(host: "192.168.1.1", port: 443, fingerprint: "cd34", now: now)
        XCTAssertEqual(exceptions.entries.count, 1)
        XCTAssertFalse(exceptions.allows(host: "192.168.1.1", port: 443, fingerprint: "ab12", now: now))
        XCTAssertEqual(try JSONDecoder().decode(CertificateExceptions.self, from: JSONEncoder().encode(exceptions)), exceptions)
        exceptions.revoke(host: "192.168.1.1", port: 443)
        XCTAssertTrue(exceptions.entries.isEmpty)
    }
}
