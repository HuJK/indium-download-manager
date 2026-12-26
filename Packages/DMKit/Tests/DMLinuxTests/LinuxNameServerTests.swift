#if canImport(CIndiumLinux)
import DMCore
@testable import DMLinux
import Foundation
#if canImport(Android)
import Android
#endif
import XCTest

/// The containers' name server, asked over its own loopback sockets.
final class LinuxNameServerTests: XCTestCase {
    private let server = LinuxNameServer.shared
    override func setUp() { server.start() }
    override func tearDown() { Firewall.shared.apply(FirewallRules()) }

    private func query(_ name: String, type: UInt16 = 1, id: UInt16 = 0x1234) -> Data {
        var out = Data([UInt8(id >> 8), UInt8(id & 0xff), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        for label in name.split(separator: ".") { out.append(UInt8(label.utf8.count)); out.append(contentsOf: label.utf8) }
        out.append(contentsOf: [0, UInt8(type >> 8), UInt8(type & 0xff), 0, 1])
        return out
    }

    private func ask(_ data: Data, tcp: Bool = false, v6: Bool = false) throws -> Data {
        let ports = try XCTUnwrap(server.ports)
        let fd = socket(v6 ? AF_INET6 : AF_INET, tcp ? SOCK_STREAM : SOCK_DGRAM, 0)
        defer { close(fd) }
        var wait = timeval(tv_sec: 12, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        let connected: Int32
        if v6 {
            var address = sockaddr_in6()
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_addr = in6addr_loopback
            address.sin6_port = (tcp ? ports.tcp6 : ports.udp6).bigEndian
            connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, 28) } }
        } else {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
            address.sin_port = (tcp ? ports.tcp4 : ports.udp4).bigEndian
            connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, 16) } }
        }
        XCTAssertEqual(connected, 0)
        let out = tcp ? Data([UInt8(data.count >> 8), UInt8(data.count & 0xff)]) + data : data
        XCTAssertEqual(out.withUnsafeBytes { send(fd, $0.baseAddress!, $0.count, 0) }, out.count)
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = recv(fd, &buffer, 4096, 0)
        guard count > 0 else { throw LinuxError(5, "no answer") }
        return Data(buffer[(tcp ? 2 : 0)..<count])
    }

    func testADroppedNameDoesNotExist() throws {
        Firewall.shared.apply(FirewallRules(names: [.init(hosts: [HostPattern("*.blocked.test")])]))
        for (tcp, v6) in [(false, false), (true, false), (false, true), (true, true)] {
            let reply = [UInt8](try ask(query("a.Blocked.test"), tcp: tcp, v6: v6))
            XCTAssertEqual(Array(reply[0..<4]), [0x12, 0x34, 0x81, 0x83], "tcp \(tcp) v6 \(v6)")
            XCTAssertEqual(reply[7], 0)
        }
    }

    /// What a container asks, under its plugin's rules.
    private func answer(_ name: String, _ policy: NetworkPolicy?) async -> [UInt8] {
        await withCheckedContinuation { done in
            LinuxNameServer.answer(query(name), limit: 512, asker: .init(policy: policy)) { done.resume(returning: [UInt8]($0 ?? Data())) }
        }
    }

    func testAPluginLooksUpWhatItMayReach() async {
        var reply = await answer("localhost", NetworkPolicy(allowedHosts: [HostPattern("example.com")]))
        XCTAssertEqual(reply[3] & 0x0f, 3)
        reply = await answer("localhost", NetworkPolicy(allowedHosts: [HostPattern("localhost")]))
        XCTAssertEqual(Array(reply.suffix(4)), [127, 0, 0, 1])
        // Some address may be reached: which one is told when connecting.
        reply = await answer("localhost", NetworkPolicy(allowedHosts: [HostPattern("10.0.0.5")]))
        XCTAssertEqual(Array(reply.suffix(4)), [127, 0, 0, 1])
    }

    func testOnlyContainersAreAnswered() throws {
        XCTAssertEqual([UInt8](try ask(query("localhost")))[3] & 0x0f, 3)
    }

    func testTheSystemAnswersTheOthers() async throws {
        let reply = await answer("localhost", nil)
        XCTAssertEqual(reply[3] & 0x0f, 0)
        XCTAssertEqual(reply[7], 1)
        XCTAssertEqual(Array(reply.suffix(4)), [127, 0, 0, 1])
    }

    /// The system would ask `.local` over mDNS: not while the rules drop it.
    func testLocalNamesFollowTheMulticastRule() throws {
        Firewall.shared.apply(FirewallRules(), fixed: [.appStore])
        let reply = [UInt8](try ask(query("_remotepairing._tcp.local", type: 12)))
        XCTAssertEqual(reply[3] & 0x0f, 3)
    }

    func testWhatIsNotAQuestion() throws {
        XCTAssertEqual([UInt8](try ask(Data([9, 9, 1, 0, 0, 2, 0, 0, 0, 0, 0, 0])))[3] & 0x0f, 1)
        XCTAssertEqual([UInt8](try ask(Data([9, 9, 0x28, 0, 0, 1, 0, 0, 0, 0, 0, 0])))[3] & 0x0f, 4)
        XCTAssertNil(DNSMessage.malformed(Data([9, 9, 0x81, 0, 0, 1, 0, 0, 0, 0, 0, 0])))
        XCTAssertNil(DNSMessage.Question(Data([9, 9, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xc0, 0x0c, 0, 1, 0, 1])), "a pointer in a question")
    }

    func testAnAnswerTooLongIsCutShort() throws {
        let question = try XCTUnwrap(DNSMessage.Question(query("example.com")))
        let records = (0..<40).map { DNSMessage.Record(type: 1, ttl: 60, data: Data([10, 0, 0, UInt8($0)])) }
        let short = [UInt8](DNSMessage.reply(to: question, code: .none, records: records, limit: 512))
        XCTAssertLessThanOrEqual(short.count, 512)
        XCTAssertEqual(short[2] & 2, 2)
        XCTAssertEqual(Int(short[7]), (short.count - 29) / 16)
        let whole = [UInt8](DNSMessage.reply(to: question, code: .none, records: records, limit: 65535))
        XCTAssertEqual(whole[2] & 2, 0)
        XCTAssertEqual(whole[7], 40)
    }
}
#endif
