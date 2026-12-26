import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#elseif canImport(WinSDK)
// Only what is used: it has a UUID, too.
import var WinSDK.AF_INET6
import struct WinSDK.in6_addr
import func WinSDK.inet_ntop
import func WinSDK.inet_pton
#endif

/// An IPv4 or IPv6 address, 4 or 16 bytes in network order. An IPv4 address mapped into IPv6
/// (`::ffff:1.2.3.4`) is the IPv4 address.
public struct IPAddress: Hashable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]
    public var isIPv6: Bool { bytes.count == 16 }

    public init?(bytes: [UInt8]) {
        guard bytes.count == 4 || bytes.count == 16 else { return nil }
        if bytes.count == 16, bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            self.bytes = Array(bytes[12...])
        } else {
            self.bytes = bytes
        }
    }

    /// Dotted-quad IPv4, or IPv6 with or without brackets; no zone.
    public init?(_ text: String) {
        var text = Substring(text)
        if text.hasPrefix("["), text.hasSuffix("]") { text = text.dropFirst().dropLast() }
        if text.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, String(text), &address) == 1 else { return nil }
            self.init(bytes: withUnsafeBytes(of: &address) { Array($0) })
        } else {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { $0.count <= 3 && $0.allSatisfy(\.isNumber) ? UInt8($0) : nil }
            guard parts.count == 4, numbers.count == 4 else { return nil }
            self.init(bytes: numbers)
        }
    }

    public var description: String {
        if !isIPv6 { return bytes.map(String.init).joined(separator: ".") }
        var address = in6_addr()
        withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes) }
        var out = [CChar](repeating: 0, count: 64)
        guard inet_ntop(AF_INET6, &address, &out, 64) != nil else { return "" }
        return String(cString: out)
    }
}

/// Where an L3 rule applies: a network and ports, written `0.0.0.0/0:5353`, `192.168.0.0/16`,
/// `[::/0]:5353`, `*:6881-6889` or `*`. Without a prefix length it is one address; without ports, every port.
public struct FirewallEndpoint: Hashable, Codable, Sendable, CustomStringConvertible {
    public struct Network: Hashable, Sendable {
        public var address: IPAddress
        public var prefix: Int
    }

    /// Nil: any address, IPv4 and IPv6.
    public var network: Network?
    public var ports: ClosedRange<UInt16>

    public init(network: Network?, ports: ClosedRange<UInt16> = 0...UInt16.max) {
        self.network = network
        self.ports = ports
    }

    public init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespaces)
        var host = Substring(text), ports: Substring?
        if text.hasPrefix("[") {
            // "[::/0]:5353" or "[::]/0:5353"
            guard let close = text.firstIndex(of: "]") else { return nil }
            var rest = text[text.index(after: close)...]
            host = text[text.index(after: text.startIndex)..<close]
            if rest.hasPrefix("/") {
                guard !host.contains("/") else { return nil }
                let end = rest.firstIndex(of: ":") ?? rest.endIndex
                host = Substring(host + rest[..<end])
                rest = rest[end...]
            }
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                ports = rest.dropFirst()
            }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            host = text[..<colon]
            ports = text[text.index(after: colon)...]
        }
        guard let range = Self.ports(ports) else { return nil }
        self.ports = range
        if host == "*" {
            network = nil
            return
        }
        let parts = host.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, let address = IPAddress(String(parts[0])) else { return nil }
        let bits = address.bytes.count * 8
        guard let prefix = parts.count == 2 ? Int(parts[1]) : bits, (0...bits).contains(prefix) else { return nil }
        network = Network(address: address, prefix: prefix)
    }

    private static func ports(_ text: Substring?) -> ClosedRange<UInt16>? {
        guard let text, text != "*" else { return 0...UInt16.max }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false).map { UInt16($0) }
        switch parts.count {
        case 1: return parts[0].map { $0...$0 }
        case 2: if let low = parts[0], let high = parts[1], low <= high { return low...high }
        default: break
        }
        return nil
    }

    public var description: String {
        let ports = ports == 0...UInt16.max ? "" : ports.count == 1 ? ":\(ports.lowerBound)" : ":\(ports.lowerBound)-\(ports.upperBound)"
        guard let network else { return "*" + ports }
        let bits = network.address.bytes.count * 8
        let address = network.prefix == bits ? "\(network.address)" : "\(network.address)/\(network.prefix)"
        return network.address.isIPv6 && !ports.isEmpty ? "[\(address)]\(ports)" : address + ports
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let value = Self(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not an address: \(text)")
        }
        self = value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// One firewall (user decision 2026-12-23): the app's, a plugin's and a task's have this same form, and a
/// connection must pass each of them (`NetworkPolicy`). Two ordered lists; in each the first rule that
/// matches says what it has to say. Any "drop" refuses; else any "allow" lets through; when neither list
/// says anything, `fallback` decides.
public struct FirewallRules: Hashable, Codable, Sendable {
    public enum Action: String, Codable, Sendable, CaseIterable { case allow, drop }

    /// L3: by address and port. Going out: where to; coming in: from where, and to which of our ports.
    public struct Packet: Hashable, Codable, Sendable, Identifiable {
        public enum Direction: String, Codable, Sendable, CaseIterable { case outbound, inbound }
        public enum Transport: String, Codable, Sendable, CaseIterable { case any, tcp, udp }

        public var id: UUID
        public var direction: Direction
        public var transport: Transport
        public var endpoints: [FirewallEndpoint]
        public var action: Action

        public init(id: UUID = UUID(), direction: Direction = .outbound, transport: Transport = .any,
                    endpoints: [FirewallEndpoint], action: Action = .drop) {
            self.id = id
            self.direction = direction
            self.transport = transport
            self.endpoints = endpoints
            self.action = action
        }

        /// A plugin's declaration leaves out what goes without saying, the id above all.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            direction = try c.decodeIfPresent(Direction.self, forKey: .direction) ?? .outbound
            transport = try c.decodeIfPresent(Transport.self, forKey: .transport) ?? .any
            endpoints = try c.decode([FirewallEndpoint].self, forKey: .endpoints)
            action = try c.decode(Action.self, forKey: .action)
        }

        /// The same rule, whatever its id.
        public func same(as other: Self) -> Bool {
            (direction, transport, endpoints, action) == (other.direction, other.transport, other.endpoints, other.action)
        }
    }

    /// L4: by host name, for whatever connects by name or asks for one.
    public struct Name: Hashable, Codable, Sendable, Identifiable {
        public var id: UUID
        public var hosts: [HostPattern]
        public var action: Action

        public init(id: UUID = UUID(), hosts: [HostPattern], action: Action = .drop) {
            self.id = id
            self.hosts = hosts
            self.action = action
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            hosts = try c.decode([HostPattern].self, forKey: .hosts)
            action = try c.decode(Action.self, forKey: .action)
        }
    }

    public var packets: [Packet]
    public var names: [Name]
    /// For what no rule speaks about: the app's firewall allows it, a plugin's drops it.
    public var fallback: Action

    private enum CodingKeys: String, CodingKey { case packets, names, fallback = "default" }

    public init(packets: [Packet] = [], names: [Name] = [], fallback: Action = .allow) {
        self.packets = packets
        self.names = names
        self.fallback = fallback
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        packets = try c.decodeIfPresent([Packet].self, forKey: .packets) ?? []
        names = try c.decodeIfPresent([Name].self, forKey: .names) ?? []
        fallback = try c.decodeIfPresent(Action.self, forKey: .fallback) ?? .allow
    }

    /// No rule of its own.
    public var isEmpty: Bool { packets.isEmpty && names.isEmpty }

    /// `first` is asked before these; what neither speaks about is this one's to say.
    public func after(_ first: FirewallRules) -> FirewallRules {
        FirewallRules(packets: first.packets + packets, names: first.names + names, fallback: fallback)
    }
}

// MARK: What one firewall says

extension FirewallRules {
    /// About a host name; nil: nothing, or it is an address (the L3 rules speak about those).
    func action(name: String) -> Action? {
        var name = name.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard IPAddress(name) == nil else { return nil }
        return names.first { $0.hosts.contains { $0.matches(host: name) } }?.action
    }

    func action(address: IPAddress, port: UInt16, transport: Packet.Transport = .tcp, direction: Packet.Direction = .outbound) -> Action? {
        packets.first { rule in
            rule.direction == direction && (rule.transport == .any || rule.transport == transport)
                && rule.endpoints.contains { $0.takes(address, port: port) }
        }?.action
    }

    /// About every address at this port, IPv4 and IPv6; `depends` when a rule looks at the address first.
    enum AnyAddress: Hashable { case same(Action?), depends }
    func action(port: UInt16, transport: Packet.Transport = .tcp) -> AnyAddress {
        var v4: Action??, v6: Action??
        for rule in packets where rule.direction == .outbound && (rule.transport == .any || rule.transport == transport) {
            for endpoint in rule.endpoints where endpoint.ports.contains(port) {
                guard let network = endpoint.network, network.prefix > 0 else {
                    if endpoint.network?.address.isIPv6 != true { v4 = v4 ?? rule.action }
                    if endpoint.network?.address.isIPv6 != false { v6 = v6 ?? rule.action }
                    continue
                }
                if (network.address.isIPv6 ? v6 : v4) == nil { return .depends }
            }
        }
        return (v4 ?? nil) == (v6 ?? nil) ? .same(v4 ?? nil) : .depends
    }

    var reachesByAddress: Bool { fallback == .allow || packets.contains { $0.direction == .outbound && $0.action == .allow } }

    func allows(_ name: Action?, _ address: Action?) -> Bool {
        if name == .drop || address == .drop { return false }
        return name == .allow || address == .allow || fallback == .allow
    }
}

/// What a program may reach: a stack of firewalls, its plugin's and its task's. Each must allow, and the
/// app's own is always asked besides (`Firewall`). Written in the same form at every level, so no engine
/// and no kind of plugin needs a rule of its own.
public struct NetworkPolicy: Hashable, Codable, Sendable {
    public var layers: [FirewallRules]

    public init(layers: [FirewallRules]) { self.layers = layers }

    /// A plugin's short form: these hosts, and nothing else. `*` is every name and every address.
    public init(allowedHosts hosts: [HostPattern]) { layers = [FirewallRules(hosts: hosts)] }

    public static let denyAll = NetworkPolicy(allowedHosts: [])
    public static let allowAll = NetworkPolicy(layers: [])

    public func adding(_ more: [FirewallRules]?) -> NetworkPolicy { NetworkPolicy(layers: layers + (more ?? []).filter { !layers.contains($0) }) }

    public enum Verdict: Hashable, Sendable {
        case allow
        case refuse(FirewallError)
        /// The rules for this port look at the address: resolve the name, then ask `allows`.
        case byAddress
    }

    /// What can be said before resolving: about the name, the port, and an address written as one.
    /// `proxied`: a proxy looks the name up and connects to it, so nobody here ever knows the address, and rules that
    /// look at it have nothing to say. The connection to the proxy itself is one like any other.
    public func screen(host: String, port: UInt16, transport: FirewallRules.Packet.Transport = .tcp, proxied: Bool = false) -> Verdict {
        var out = Verdict.allow
        for rules in layers {
            let name = rules.action(name: host)
            if let address = IPAddress(host) {
                guard rules.allows(nil, rules.action(address: address, port: port, transport: transport)) else {
                    return .refuse(FirewallError(layer: 3, target: "\(host):\(port)"))
                }
                continue
            }
            if name == .drop { return .refuse(FirewallError(layer: 4, target: host)) }
            switch rules.action(port: port, transport: transport) {
            case .depends where proxied:
                guard rules.allows(name, nil) else { return .refuse(FirewallError(layer: 4, target: host)) }
            case .depends: out = .byAddress
            case .same(let address):
                guard rules.allows(name, address) else {
                    return .refuse(FirewallError(layer: address == .drop ? 3 : 4, target: address == .drop ? "\(host):\(port)" : host))
                }
            }
        }
        return out
    }

    public func screen(_ url: URL, proxied: Bool = false) -> Verdict {
        guard let host = url.host, !host.isEmpty else { return .allow }
        return screen(host: host, port: Self.port(of: url), proxied: proxied)
    }

    /// Whether a connection to this address may be made. `name`: what it was asked for by.
    public func allows(_ address: IPAddress, port: UInt16, transport: FirewallRules.Packet.Transport = .tcp,
                       direction: FirewallRules.Packet.Direction = .outbound, name: String? = nil) -> Bool {
        layers.allSatisfy { $0.allows(name.flatMap($0.action(name:)), $0.action(address: address, port: port, transport: transport, direction: direction)) }
    }

    /// Every layer lets the name through as a name: connections to its addresses count as made to it.
    public func names(_ name: String) -> Bool { !layers.isEmpty && layers.allSatisfy { $0.action(name: name) != .drop && ($0.action(name: name) == .allow || $0.reachesByAddress) } && layers.contains { $0.action(name: name) == .allow } }

    /// Whether looking a name up is of any use: the name, or some address, may be connected to.
    public func mayLookUp(_ name: String) -> Bool {
        layers.allSatisfy { $0.action(name: name) != .drop && ($0.action(name: name) == .allow || $0.reachesByAddress) }
    }

    /// http and https only, and nothing the names or ports already rule out. Addresses are looked at when connecting.
    public func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return false }
        if case .refuse = screen(url) { return false }
        return true
    }

    public static func port(of url: URL) -> UInt16 {
        url.port.flatMap { UInt16(exactly: $0) } ?? (["https", "wss"].contains(url.scheme?.lowercased() ?? "") ? 443 : url.scheme?.lowercased() == "ftp" ? 21 : 80)
    }
}

extension FirewallRules {
    /// One firewall for work several plugins have a part in (a Gopeed task): what any of them drops is dropped,
    /// else what any of them allows goes through.
    public static func shared(_ all: [FirewallRules]) -> FirewallRules {
        guard all.count > 1 else { return all.first ?? FirewallRules(fallback: .drop) }
        func ordered<T>(_ rules: [T], _ action: (T) -> Action) -> [T] { rules.filter { action($0) == .drop } + rules.filter { action($0) == .allow } }
        return FirewallRules(packets: ordered(all.flatMap(\.packets), \.action), names: ordered(all.flatMap(\.names), \.action),
                             fallback: all.contains { $0.fallback == .allow } ? .allow : .drop)
    }
}

/// A policy that can change while programs run under it: the user edits a plugin's rules.
public final class LivePolicy: @unchecked Sendable {
    private let lock = NSLock()
    private var policy: NetworkPolicy
    public init(_ policy: NetworkPolicy) { self.policy = policy }
    public var current: NetworkPolicy {
        get { lock.withLock { policy } }
        set { lock.withLock { policy = newValue } }
    }
}

public extension FirewallRules {
    /// A plugin's declaration in short: hosts it may reach (`network`), the kinds of socket it opens
    /// (`sockets`: "tcp", "udp"; both when it names none) and whether others may connect to it ("listen").
    init(hosts: [HostPattern], sockets: [String] = []) {
        self.init(fallback: .drop)
        // The same declaration makes the same rules.
        func id(_ n: Int) -> UUID { UUID(uuidString: "00000000-0000-4000-8000-00000000000\(n)")! }
        let names = hosts.filter { IPAddress($0.raw) == nil }, addresses = hosts.compactMap { IPAddress($0.raw) == nil ? nil : FirewallEndpoint($0.raw) }
        if !names.isEmpty { self.names = [Name(id: id(1), hosts: names, action: .allow)] }
        let kinds = sockets.compactMap(Packet.Transport.init(rawValue:))
        let reached = (hosts.contains { $0.raw == "*" } ? [FirewallEndpoint(network: nil)] : []) + addresses
        if !reached.isEmpty {
            packets = [Packet(id: id(2), transport: kinds.count == 1 ? kinds[0] : .any, endpoints: reached, action: .allow)]
        }
        if sockets.contains("listen") { packets.append(Packet(id: id(3), direction: .inbound, endpoints: [FirewallEndpoint(network: nil)], action: .allow)) }
    }
}

extension FirewallEndpoint {
    func takes(_ address: IPAddress, port: UInt16) -> Bool {
        guard ports.contains(port) else { return false }
        guard let network else { return true }
        guard network.address.isIPv6 == address.isIPv6 else { return false }
        let whole = network.prefix / 8, bits = network.prefix % 8
        guard network.address.bytes[0..<whole] == address.bytes[0..<whole] else { return false }
        guard bits > 0 else { return true }
        let mask = UInt8(truncatingIfNeeded: 0xff << (8 - bits))
        return network.address.bytes[whole] & mask == address.bytes[whole] & mask
    }
}

public extension FirewallRules.Packet {
    /// The App Store build's rule, which its user cannot remove: nothing goes to mDNS (5353) or to the
    /// device's own pairing service (49152). The two of them could be used to install apps from the
    /// device itself (docs/architecture-next.md, "firewall"). IPv6 is included: the IPv4 half alone
    /// could be walked around.
    static let appStore = Self(
        id: UUID(uuidString: "00000000-0000-4000-8000-000000005353")!,
        endpoints: ["0.0.0.0/0:5353", "0.0.0.0/0:49152", "[::/0]:5353", "[::/0]:49152"].compactMap(FirewallEndpoint.init))
}

public extension HostPattern {
    /// A name rule's line: `example.com`, `*.example.com` or `*`; nil for anything else (an address,
    /// a URL, a space).
    static func rule(_ text: String) -> HostPattern? {
        var text = text.trimmingCharacters(in: .whitespaces).lowercased()
        if text == "*" { return HostPattern("*") }
        if text.hasSuffix(".") { text.removeLast() }
        let name = text.hasPrefix("*.") ? String(text.dropFirst(2)) : text
        guard !name.isEmpty, name.count <= 253, IPAddress(name) == nil,
              name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  !label.isEmpty && label.count <= 63 && label.unicodeScalars.allSatisfy {
                      $0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "-" || $0 == "_"
                  }
              }) else { return nil }
        // Requests carry such names in their ASCII form (Chinese ones, for example, are like `xn--fiq228c.xn--kpry57d`).
        let ascii = name.allSatisfy(\.isASCII) ? name : URL(string: "http://\(name)/")?.host ?? name
        return HostPattern((text.hasPrefix("*.") ? "*." : "") + ascii)
    }
}
