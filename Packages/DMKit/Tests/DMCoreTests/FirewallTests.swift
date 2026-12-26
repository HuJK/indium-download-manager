import CFirewall
import Foundation
import XCTest
#if canImport(Android)
import Android
#endif
@testable import DMCore
#if canImport(WinSDK)
import WinSDK
#endif

final class FirewallTests: XCTestCase {
    private let firewall = Firewall.shared
    override func tearDown() { firewall.apply(FirewallRules()) }

    private func packet(_ endpoints: String..., direction: FirewallRules.Packet.Direction = .outbound,
                        transport: FirewallRules.Packet.Transport = .any, then action: FirewallRules.Action) -> FirewallRules.Packet {
        FirewallRules.Packet(direction: direction, transport: transport, endpoints: endpoints.map { FirewallEndpoint($0)! }, action: action)
    }

    func testEndpointsReadAndWrite() {
        for (text, written) in [("0.0.0.0/0:5353", "0.0.0.0/0:5353"), ("192.168.0.0/16", "192.168.0.0/16"), ("10.0.0.1", "10.0.0.1"),
                                ("[::/0]:5353", "[::/0]:5353"), ("[::]/0:49152", "[::/0]:49152"), ("fe80::/10", "fe80::/10"),
                                ("::1", "::1"), ("[::1]:80", "[::1]:80"), ("*", "*"), ("*:6881-6889", "*:6881-6889"), (" *:* ", "*")] {
            XCTAssertEqual(FirewallEndpoint(text)?.description, written, text)
        }
        for text in ["", "example.com", "1.2.3", "1.2.3.4/33", "1.2.3.4:70000", "1.2.3.4:9-3", "[::1", "::1/129", "1.2.3.4/", "1.2.3.4:"] {
            XCTAssertNil(FirewallEndpoint(text), text)
        }
        let rules = FirewallRules(packets: [packet("[::/0]:5353", "10.0.0.0/8", then: .drop)], names: [.init(hosts: [HostPattern("*.a.com")])])
        XCTAssertEqual(try JSONDecoder().decode(FirewallRules.self, from: JSONEncoder().encode(rules)), rules)
    }

    func testTheAppStoreRuleCoversBothFamiliesAndLoopback() {
        firewall.apply(FirewallRules(packets: [packet("*", then: .allow)]), fixed: [.appStore])
        XCTAssertEqual(FirewallRules.Packet.appStore.endpoints.count, 4)
        for address in ["127.0.0.1", "224.0.0.251", "192.168.1.5", "::1", "ff02::fb", "::ffff:127.0.0.1"] {
            for port in [5353, 49152] as [UInt16] {
                for transport in FirewallRules.Packet.Transport.allCases {
                    XCTAssertFalse(firewall.allows(IPAddress(address)!, port: port, transport: transport), "\(address) \(port)")
                }
            }
            XCTAssertTrue(firewall.allows(IPAddress(address)!, port: 443))
        }
        // Told from the port: no resolving, no detour.
        XCTAssertEqual(firewall.screen(host: "example.com", port: 443), .allow)
        XCTAssertEqual(firewall.screen(host: "example.com", port: 49152), .refuse(FirewallError(layer: 3, target: "example.com:49152")))
        XCTAssertEqual(firewall.screen(URL(string: "http://127.0.0.1:49152/")!), .refuse(FirewallError(layer: 3, target: "127.0.0.1:49152")))
    }

    func testTheFirstMatchDecides() {
        firewall.apply(FirewallRules(packets: [packet("192.168.0.0/16:80", then: .allow), packet("192.168.0.0/16", "10.1.2.0/23", then: .drop),
                                               packet("*:53", transport: .udp, then: .drop)]))
        XCTAssertTrue(firewall.allows(IPAddress("192.168.3.4")!, port: 80))
        XCTAssertFalse(firewall.allows(IPAddress("192.168.3.4")!, port: 81))
        XCTAssertFalse(firewall.allows(IPAddress("10.1.3.255")!, port: 1))
        XCTAssertTrue(firewall.allows(IPAddress("10.1.4.0")!, port: 1))
        XCTAssertFalse(firewall.allows(IPAddress("8.8.8.8")!, port: 53, transport: .udp))
        XCTAssertTrue(firewall.allows(IPAddress("8.8.8.8")!, port: 53, transport: .tcp))
        XCTAssertEqual(firewall.screen(host: "nas.example", port: 80), .byAddress)
        XCTAssertEqual(firewall.screen(host: "192.168.0.9", port: 81), .refuse(FirewallError(layer: 3, target: "192.168.0.9:81")))
        XCTAssertTrue(firewall.hasCustomRules)
    }

    func testOnlyOneFamilyBlockedNeedsTheAddress() {
        firewall.apply(FirewallRules(packets: [packet("0.0.0.0/0:80", then: .drop)]))
        XCTAssertEqual(firewall.screen(host: "example.com", port: 80), .byAddress)
        firewall.apply(FirewallRules(packets: [packet("0.0.0.0/0:80", then: .drop), packet("::/0", then: .drop), packet("10.0.0.0/8", then: .allow)]))
        XCTAssertEqual(firewall.screen(host: "example.com", port: 80), .refuse(FirewallError(layer: 3, target: "example.com:80")))
    }

    func testNames() {
        firewall.apply(FirewallRules(names: [.init(hosts: [HostPattern("ok.example.com")], action: .allow), .init(hosts: [HostPattern("*.example.com"), HostPattern("ads.net")])]))
        XCTAssertTrue(firewall.allows(name: "ok.example.com"))
        XCTAssertFalse(firewall.allows(name: "Example.com."))
        XCTAssertFalse(firewall.allows(name: "a.b.example.com"))
        XCTAssertFalse(firewall.allows(name: "ads.net"))
        XCTAssertTrue(firewall.allows(name: "x.ads.net"))
        // A list that allows only what it names leaves addresses to the L3 rules.
        firewall.apply(FirewallRules(names: [.init(hosts: [HostPattern("a.com")], action: .allow), .init(hosts: [HostPattern("*")])]))
        XCTAssertTrue(firewall.allows(name: "a.com"))
        XCTAssertFalse(firewall.allows(name: "b.com"))
        XCTAssertTrue(firewall.allows(name: "1.2.3.4"))
        for (text, ok) in [("*.example.com", true), ("\u{4E2D}\u{6587}.\u{53F0}\u{7063}", true), ("*", true), ("a_b.c", true), ("http://a.com", false), ("1.2.3.4", false), ("a..b", false), ("a b", false), ("*.*", false)] {
            XCTAssertEqual(HostPattern.rule(text) != nil, ok, text)
        }
        #if canImport(Darwin)
        XCTAssertEqual(HostPattern.rule("*.\u{4E2D}\u{6587}.\u{53F0}\u{7063}")?.raw, "*.xn--fiq228c.xn--kpry57d")
        #endif
    }

    private func check(_ direction: Int, _ proto: Int, _ address: String, _ port: UInt16, fd: Int32 = -1, scope: Int32 = 0) -> Bool {
        var peer = sockaddr_in()
        peer.sin_family = .init(AF_INET)
        peer.sin_port = port.bigEndian
        inet_pton(AF_INET, address, &peer.sin_addr)
        return withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { indium_fw_check(scope, Int32(direction), Int32(proto), $0, fd) != 0 }
        }
    }

    private func verdict(_ policy: NetworkPolicy, _ host: String, _ port: UInt16 = 443) -> NetworkPolicy.Verdict { policy.screen(host: host, port: port) }

    func testAPluginReachesWhatItDeclares() throws {
        let policy = NetworkPolicy(allowedHosts: ["example.com", "*.cdn.example.com", "10.0.0.5"].map(HostPattern.init))
        for (host, ok) in [("example.com", true), ("a.cdn.example.com", true), ("10.0.0.5", true), ("10.0.0.6", false), ("8.8.8.8", false)] {
            XCTAssertEqual(verdict(policy, host) != .refuse(FirewallError(layer: IPAddress(host) == nil ? 4 : 3, target: IPAddress(host) == nil ? host : host + ":443")), ok, host)
        }
        XCTAssertEqual(verdict(policy, "other.com"), .byAddress, "it may turn out to be 10.0.0.5")
        XCTAssertEqual(verdict(NetworkPolicy(allowedHosts: [HostPattern("*")]), "8.8.8.8"), .allow)
        XCTAssertEqual(verdict(.denyAll, "example.com"), .refuse(FirewallError(layer: 4, target: "example.com")))
        XCTAssertEqual(verdict(.allowAll, "example.com"), .allow)
        // Going to an address that was asked for by an allowed name is fine; the bare address is not.
        XCTAssertTrue(policy.allows(IPAddress("93.184.216.34")!, port: 443, name: "example.com"))
        XCTAssertFalse(policy.allows(IPAddress("93.184.216.34")!, port: 443))
        XCTAssertFalse(policy.allows(URL(string: "ftp://example.com/")!))
        XCTAssertTrue(policy.allows(URL(string: "https://example.com/")!))
    }

    func testEveryLayerMustAllow() {
        let plugin = FirewallRules(hosts: [HostPattern("*.example.com")])
        let task = FirewallRules(names: [.init(hosts: [HostPattern("ads.example.com")], action: .drop)])
        let both = NetworkPolicy(layers: [plugin]).adding([task])
        XCTAssertEqual(verdict(both, "www.example.com"), .allow)
        XCTAssertEqual(verdict(both, "ads.example.com"), .refuse(FirewallError(layer: 4, target: "ads.example.com")))
        XCTAssertEqual(verdict(both, "other.com"), .refuse(FirewallError(layer: 4, target: "other.com")))
        XCTAssertEqual(both.adding([task]), both, "the same layer twice says nothing new")
        firewall.apply(FirewallRules(packets: [packet("*:8080", then: .drop)]))
        XCTAssertEqual(firewall.screen(host: "www.example.com", port: 8080, within: both), .refuse(FirewallError(layer: 3, target: "www.example.com:8080")))
        XCTAssertEqual(firewall.screen(host: "www.example.com", port: 443, within: both), .allow)
        XCTAssertEqual(firewall.screen(host: "other.com", port: 443, within: both), .refuse(FirewallError(layer: 4, target: "other.com")))
        XCTAssertEqual(firewall.screen(host: "other.com", port: 443), .allow)
    }

    func testTheUsersRulesForAPluginComeFirst() {
        let declared = FirewallRules(hosts: [HostPattern("*.example.com")])
        // Stricter: one host less. Looser: one more.
        let rules = declared.after(FirewallRules(names: [.init(hosts: [HostPattern("ads.example.com")], action: .drop), .init(hosts: [HostPattern("mirror.net")], action: .allow)]))
        XCTAssertEqual(rules.fallback, .drop)
        let policy = NetworkPolicy(layers: [rules])
        XCTAssertEqual(verdict(policy, "www.example.com"), .allow)
        XCTAssertEqual(verdict(policy, "mirror.net"), .allow)
        XCTAssertNotEqual(verdict(policy, "ads.example.com"), .allow)
        XCTAssertNotEqual(verdict(policy, "elsewhere.net"), .allow)
    }

    func testADeclarationReadsWithoutIds() throws {
        let text = """
        { "default": "drop", "names": [{ "hosts": ["example.com"], "action": "allow" }],
          "packets": [{ "transport": "udp", "endpoints": ["*:6881-6889"], "action": "allow" }] }
        """
        let policy = NetworkPolicy(layers: [try JSONDecoder().decode(FirewallRules.self, from: Data(text.utf8))])
        XCTAssertTrue(policy.allows(IPAddress("1.2.3.4")!, port: 6885, transport: .udp))
        XCTAssertFalse(policy.allows(IPAddress("1.2.3.4")!, port: 6885, transport: .tcp))
        XCTAssertEqual(verdict(policy, "example.com"), .allow)
    }

    func testAScopeOfItsOwn() {
        let (out, tcp) = (INDIUM_FW_OUTBOUND, INDIUM_FW_TCP), scope: Int32 = 900
        FirewallRules(hosts: [HostPattern("example.com"), HostPattern("10.0.0.5")]).fill(scope: scope)
        XCTAssertTrue(check(out, tcp, "10.0.0.5", 80, scope: scope))
        XCTAssertFalse(check(out, tcp, "9.9.9.9", 80, scope: scope))
        XCTAssertTrue(check(out, tcp, "9.9.9.9", 80), "the app's own table does not mind")
        // The address of a name it may use, for as long as the answer holds.
        IPAddress("9.9.9.9")!.learn(scope: scope, seconds: 60)
        XCTAssertTrue(check(out, tcp, "9.9.9.9", 80, scope: scope))
        firewall.apply(FirewallRules(packets: [packet("9.9.9.9", then: .drop)]))
        XCTAssertFalse(check(out, tcp, "9.9.9.9", 80, scope: scope), "both must allow")
        firewall.apply(FirewallRules())
        FirewallRules(hosts: [HostPattern("example.com")]).fill(scope: scope)
        XCTAssertFalse(check(out, tcp, "9.9.9.9", 80, scope: scope), "new rules forget the old answers")
    }

    func testOnlyNamedPeersComeIn() throws {
        let (into, out) = (INDIUM_FW_INBOUND, INDIUM_FW_OUTBOUND)
        let (tcp, udp) = (INDIUM_FW_TCP, INDIUM_FW_UDP)
        XCTAssertTrue(check(into, tcp, "8.8.8.8", 1000))
        firewall.apply(FirewallRules(packets: [packet("192.168.1.0/24", direction: .inbound, then: .allow), packet("*", direction: .inbound, then: .drop)]))
        XCTAssertTrue(check(into, tcp, "192.168.1.7", 1000))
        XCTAssertFalse(check(into, tcp, "192.168.2.7", 1000))
        XCTAssertTrue(check(into, tcp, "127.0.0.1", 1000), "the app reaches its own plugins")
        XCTAssertTrue(check(out, tcp, "192.168.2.7", 1000), "nothing said about going out")
        // An answer to a datagram we sent is not a stranger.
        XCTAssertFalse(check(into, udp, "8.8.4.4", 4000))
        XCTAssertTrue(check(out, udp, "8.8.4.4", 4000))
        XCTAssertTrue(check(into, udp, "8.8.4.4", 4000))
        XCTAssertFalse(check(into, udp, "8.8.4.4", 4001))
        XCTAssertFalse(check(into, tcp, "8.8.4.4", 4000))
    }

    #if canImport(Darwin)
    func testAnIncomingRuleLooksAtOurPort() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(fd) }
        var local = sockaddr_in()
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr.s_addr = UInt32(0x7f000001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &local) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(Darwin.bind(fd, $0, length), 0)
                XCTAssertEqual(getsockname(fd, $0, &length), 0)
            }
        }
        let port = UInt16(bigEndian: local.sin_port)
        firewall.apply(FirewallRules(packets: [packet("*:\(port)", direction: .inbound, then: .drop)]))
        XCTAssertFalse(check(INDIUM_FW_INBOUND, INDIUM_FW_TCP, "9.9.9.9", 5, fd: fd))
        firewall.apply(FirewallRules(packets: [packet("*:\(port == 1 ? 2 : port - 1)", direction: .inbound, then: .drop)]))
        XCTAssertTrue(check(INDIUM_FW_INBOUND, INDIUM_FW_TCP, "9.9.9.9", 5, fd: fd))
    }
    #endif

    private struct Recorder: HTTPTransport {
        let name: String
        func send(_ request: HTTPRequest) async throws -> HTTPResponse { throw UserFacingError(name) }
    }

    func testPluginRequestsTakeTheTunnelOnlyWhenAddressesMatter() async {
        func way(_ url: String) async -> String {
            let transport = FirewallTransport(Recorder(name: "direct"), byAddress: Recorder(name: "tunnel"))
            do { _ = try await transport.send(HTTPRequest(url: URL(string: url)!)); return "" } catch let error as FirewallError { return "L\(error.layer)" } catch { return error.localizedDescription }
        }
        var way1 = await way("https://example.com/"); XCTAssertEqual(way1, "direct")
        firewall.apply(FirewallRules(packets: [packet("10.0.0.0/8", then: .drop)], names: [.init(hosts: [HostPattern("bad.com")])]))
        way1 = await way("https://example.com/"); XCTAssertEqual(way1, "tunnel")
        way1 = await way("https://bad.com/"); XCTAssertEqual(way1, "L4")
        way1 = await way("https://10.2.3.4/"); XCTAssertEqual(way1, "L3")
        way1 = await way("https://11.2.3.4/"); XCTAssertEqual(way1, "direct")
        // Without a tunnel: resolved and checked first.
        firewall.apply(FirewallRules(packets: [packet("127.0.0.0/8", "::1", then: .drop)]))
        do {
            _ = try await FirewallTransport(Recorder(name: "direct")).send(HTTPRequest(url: URL(string: "http://localhost/")!))
            XCTFail("went out")
        } catch { XCTAssertEqual(error as? FirewallError, FirewallError(layer: 3, target: "localhost:80")) }
    }
}
