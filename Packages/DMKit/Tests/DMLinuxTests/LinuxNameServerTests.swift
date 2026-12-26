#if canImport(CIndiumLinux)
import DMCore
@testable import DMLinux
import Foundation
import XCTest
#if canImport(Glibc)
import Glibc
// An enumeration there.
private let SOCK_STREAM = Int32(Glibc.SOCK_STREAM.rawValue), SOCK_DGRAM = Int32(Glibc.SOCK_DGRAM.rawValue)
#elseif canImport(Android)
import Android
#endif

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
        let port = tcp ? (v6 ? ports.tcp6 : ports.tcp4) : (v6 ? ports.udp6 : ports.udp4)
        let out = tcp ? Data([UInt8(data.count >> 8), UInt8(data.count & 0xff)]) + data : data
        guard let answer = askOnce(out, port: port, tcp: tcp, v6: v6, seconds: 12) else { throw LinuxError(5, "no answer") }
        return tcp ? Data(answer.dropFirst(2)) : answer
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

    /// What a server answered: whole names in it, without the aliases on the way, and nothing made of what is broken.
    func testAnotherServersAnswer() throws {
        func name(_ labels: String) -> [UInt8] { labels.split(separator: ".").flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) } + [0] }
        func record(_ type: UInt8, _ data: [UInt8]) -> [UInt8] { [0xc0, 12, 0, type, 0, 1, 0, 1, 0x51, 0x80, 0, UInt8(data.count)] + data }
        var head = [UInt8](query("example.com", type: 15))
        (head[2], head[3], head[7]) = (0x81, 0x80, 3)
        let message = head + record(5, name("mail.example.com")) + record(15, [0, 10, 4] + Array("mail".utf8) + [0xc0, 12]) + record(16, [2, 0x68, 0x69])
        XCTAssertEqual(DNSMessage.records(of: 15, in: message), [.init(type: 15, ttl: 86400, data: Data([0, 10] + name("mail.example.com")))])
        XCTAssertEqual(DNSMessage.records(of: 16, in: message)?.map(\.data), [Data([2, 0x68, 0x69])])
        XCTAssertEqual(DNSMessage.records(of: DNSMessage.anyType, in: message)?.map(\.type), [5, 15, 16])
        XCTAssertNil(DNSMessage.records(of: 15, in: [UInt8](query("example.com", type: 15))), "a question")
        for length in 0..<message.count { XCTAssertNil(DNSMessage.records(of: 15, in: Array(message.prefix(length))), "\(length) bytes") }
        var round = message
        round[head.count + 1] = UInt8(head.count) // a name that points at itself
        XCTAssertNil(DNSMessage.records(of: 15, in: round))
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
