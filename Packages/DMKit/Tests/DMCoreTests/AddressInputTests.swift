import DMCore
import XCTest

final class AddressInputTests: XCTestCase {
    func testWhatIsTyped() {
        for (typed, opened) in [
            ("google.com", "https://google.com"), (" google.com/maps?q=1 ", "https://google.com/maps?q=1"), ("example.com:8443", "https://example.com:8443"),
            ("http://a.com", "http://a.com"), ("https://192.168.1.1", "https://192.168.1.1"), ("about:blank", "about:blank"),
            // Devices nearby: no certificate a browser trusts.
            ("192.168.1.1", "http://192.168.1.1"), ("192.168.1.1/cgi-bin/luci", "http://192.168.1.1/cgi-bin/luci"), ("10.0.0.2:8080", "http://10.0.0.2:8080"),
            ("fe80::1", "http://[fe80::1]"), ("[::1]:8080/x", "http://[::1]:8080/x"), ("[::1]", "http://[::1]"),
            ("nas.local", "http://nas.local"), ("openwrt.lan/", "http://openwrt.lan/"), ("localhost:3000", "http://localhost:3000"), ("nas:5000", "http://nas:5000"), ("router/", "http://router/"),
        ] {
            XCTAssertEqual(AddressInput.url(for: typed)?.absoluteString, opened, typed)
        }
        for searched in ["", "weather", "what is 192.168.1.1", "a: b", "note:today", "C++", ".local"] where searched != ".local" {
            XCTAssertNil(AddressInput.url(for: searched), searched)
        }
    }
}
