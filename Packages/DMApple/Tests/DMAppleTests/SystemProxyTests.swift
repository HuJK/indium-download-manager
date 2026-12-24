import CFNetwork
@testable import DMApple
import XCTest

final class SystemProxyTests: XCTestCase {
    func testWhatTheSystemSaysBecomesAnAddress() {
        XCTAssertEqual(SystemProxy.address([kCFProxyTypeKey: kCFProxyTypeNone]), "")
        XCTAssertEqual(SystemProxy.address([kCFProxyTypeKey: kCFProxyTypeHTTPS, kCFProxyHostNameKey: "10.0.0.1", kCFProxyPortNumberKey: 8080]), "http://10.0.0.1:8080")
        XCTAssertEqual(SystemProxy.address([kCFProxyTypeKey: kCFProxyTypeSOCKS, kCFProxyHostNameKey: "::1", kCFProxyPortNumberKey: 9050]), "socks5h://[::1]:9050")
        XCTAssertNil(SystemProxy.address([kCFProxyTypeKey: kCFProxyTypeAutoConfigurationURL]))
    }
}
