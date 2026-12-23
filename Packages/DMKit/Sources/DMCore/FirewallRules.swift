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
import WinSDK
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

/// 防火牆設定 (user decision 2026-12-22): two ordered lists. In each the first rule that matches
/// decides, and what no rule matches goes through; a plugin's own permissions still apply on top.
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
    }

    public var packets: [Packet]
    public var names: [Name]

    public init(packets: [Packet] = [], names: [Name] = []) {
        self.packets = packets
        self.names = names
    }
}

public extension FirewallRules.Packet {
    /// The App Store build's rule, which its user cannot remove: nothing goes to mDNS (5353) or to the
    /// device's own pairing service (49152). The two of them could be used to install apps from the
    /// device itself (docs/architecture-next.md, 「防火牆」). IPv6 is included: the IPv4 half alone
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
        // Requests carry such names in their ASCII form (`中文.台灣` is `xn--fiq228c.xn--kpry57d`).
        let ascii = name.allSatisfy(\.isASCII) ? name : URL(string: "http://\(name)/")?.host ?? name
        return HostPattern((text.hasPrefix("*.") ? "*." : "") + ascii)
    }
}
