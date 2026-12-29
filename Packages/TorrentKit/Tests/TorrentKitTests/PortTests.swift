#if os(Windows)
@testable import TorrentKit
import WinSDK
import XCTest

final class PortTests: XCTestCase {
    /// Another program has the port for itself alone, on all addresses: the system does not say then that it is in use, but that we may not have it.
    func testAPortThatIsDenied() throws {
        for (name, kind) in [("TCP", SOCK_STREAM), ("UDP", SOCK_DGRAM)] {
            let other = socket(AF_INET, kind, 0)
            defer { closesocket(other) }
            var alone: Int32 = 1, address = sockaddr_in(), length = Int32(MemoryLayout<sockaddr_in>.size)
            address.sin_family = ADDRESS_FAMILY(AF_INET)
            // (SO_EXCLUSIVEADDRUSE)
            XCTAssertEqual(withUnsafeBytes(of: &alone) { setsockopt(other, SOL_SOCKET, ~SO_REUSEADDR, $0.bindMemory(to: CChar.self).baseAddress, 4) }, 0)
            XCTAssertTrue(withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(other, $0, length) == 0 && getsockname(other, $0, &length) == 0 }
            })
            let port = Int(address.sin_port.bigEndian)
            XCTAssertNotEqual(try TorrentSession(settings: .localOnly(port: port)).listenPort, 0, "another program has \(name) \(port)")
        }
    }
}
#endif
