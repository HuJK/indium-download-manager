import CFirewall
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

/// A connection the firewall refused.
public struct FirewallError: Error, LocalizedError, Hashable, Sendable {
    /// The rule list that refused it: 3 (addresses) or 4 (names).
    public var layer: Int
    public var target: String

    public init(layer: Int, target: String) {
        self.layer = layer
        self.target = target
    }

    public var errorDescription: String? { "防火牆擋下了到 \(target) 的連線（L\(layer) 規則）" }
}

/// The firewall in force: one per process. Whoever connects asks it, each at its own place:
/// - by name before resolving (`screen`): `fetch`, the browser proxy, downloads, the Linux
///   environment's name server;
/// - by address before connecting (`allows`, or `indium_fw_check` from C): the browser proxy and the
///   tunnel for `fetch`, the Linux environment's sockets, libtorrent's sockets.
public final class Firewall: @unchecked Sendable {
    public static let shared = Firewall()

    private let lock = NSLock()
    private var names: [FirewallRules.Name] = []
    private var packets: [FirewallRules.Packet] = []
    private var custom = false

    public init() {}

    /// Puts rules in force. `fixed` come first and are not the user's to change.
    public func apply(_ rules: FirewallRules, fixed: [FirewallRules.Packet] = []) {
        let packets = fixed + rules.packets
        let table = packets.flatMap { rule in rule.endpoints.map { Self.entry(rule, $0) } }
        lock.withLock {
            names = rules.names
            self.packets = packets
            custom = !rules.names.isEmpty || !rules.packets.isEmpty
            // The table is the process's: only the shared firewall fills it.
            if self === Firewall.shared { indium_fw_set(table, table.count) }
        }
    }

    private static func entry(_ rule: FirewallRules.Packet, _ endpoint: FirewallEndpoint) -> indium_fw_rule {
        var entry = indium_fw_rule()
        entry.direction = UInt8(rule.direction == .outbound ? INDIUM_FW_OUTBOUND : INDIUM_FW_INBOUND)
        entry.allow = rule.action == .allow ? 1 : 0
        entry.protocol = UInt8(rule.transport.number)
        entry.low = endpoint.ports.lowerBound
        entry.high = endpoint.ports.upperBound
        if let network = endpoint.network {
            entry.family = network.address.isIPv6 ? 6 : 4
            entry.prefix = UInt8(network.prefix)
            withUnsafeMutableBytes(of: &entry.address) { $0.copyBytes(from: network.address.bytes) }
        }
        return entry
    }

    /// Whether the user made rules. The fixed one alone does not count: what it blocks can be told
    /// from the port, so nothing has to take a detour for it.
    public var hasCustomRules: Bool { lock.withLock { custom } }

    // MARK: Names (L4)

    /// Whether a host name may be used. Addresses are not names: the L3 rules decide about them.
    public func allows(name: String) -> Bool {
        var name = name.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard IPAddress(name) == nil else { return true }
        return lock.withLock { names.first { $0.hosts.contains { $0.matches(host: name) } } }?.action != .drop
    }

    // MARK: Addresses (L3)

    public func allows(_ address: IPAddress, port: UInt16, transport: FirewallRules.Packet.Transport = .tcp) -> Bool {
        indium_fw_allows(Int32(INDIUM_FW_OUTBOUND), Int32(transport.number), address.isIPv6 ? 6 : 4, address.bytes, port) != 0
    }

    public enum Verdict: Hashable, Sendable {
        case allow
        case refuse(FirewallError)
        /// The rules for this port look at the address: resolve the name, then ask `allows`.
        case byAddress
    }

    /// What can be said before resolving: about the name, the port, and an address written as one.
    public func screen(host: String, port: UInt16, transport: FirewallRules.Packet.Transport = .tcp) -> Verdict {
        guard allows(name: host) else { return .refuse(FirewallError(layer: 4, target: host)) }
        let refused = Verdict.refuse(FirewallError(layer: 3, target: "\(host):\(port)"))
        if let address = IPAddress(host) { return allows(address, port: port, transport: transport) ? .allow : refused }
        // The first rule for this port and every address decides, unless one about some addresses comes before it.
        var v4: Bool?, v6: Bool?
        for rule in lock.withLock({ packets }) where rule.direction == .outbound {
            guard rule.transport == .any || rule.transport == transport else { continue }
            for endpoint in rule.endpoints where endpoint.ports.contains(port) {
                let allow = rule.action == .allow
                guard let network = endpoint.network, network.prefix > 0 else {
                    if endpoint.network?.address.isIPv6 != true { v4 = v4 ?? allow }
                    if endpoint.network?.address.isIPv6 != false { v6 = v6 ?? allow }
                    continue
                }
                if (network.address.isIPv6 ? v6 : v4) == nil { return .byAddress }
            }
        }
        switch (v4 ?? true, v6 ?? true) {
        case (true, true): return .allow
        case (false, false): return refused
        default: return .byAddress
        }
    }

    public func screen(_ url: URL) -> Verdict {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return .allow }
        let port = url.port.flatMap { UInt16(exactly: $0) } ?? (["https", "wss"].contains(scheme) ? 443 : scheme == "ftp" ? 21 : 80)
        return screen(host: host, port: port)
    }

    /// Resolves a name and keeps the addresses the rules allow; throws `FirewallError` when none is left.
    public func resolve(_ host: String, port: UInt16) async throws -> [IPAddress] {
        let addresses = try await Self.lookUp(host)
        let allowed = addresses.filter { allows($0, port: port) }
        guard !allowed.isEmpty else { throw FirewallError(layer: 3, target: "\(host):\(port)") }
        return allowed
    }

    /// For a connection someone else makes (the system's background downloads): checked once, before
    /// it starts. Every address the name has must be allowed, because the system picks one itself.
    public func check(_ url: URL) async throws {
        switch screen(url) {
        case .allow: return
        case .refuse(let error): throw error
        case .byAddress:
            guard let host = url.host else { return }
            let port = url.port.flatMap { UInt16(exactly: $0) } ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
            // A name that does not resolve fails by itself, with the system's own message.
            guard let addresses = try? await Self.lookUp(host) else { return }
            guard addresses.allSatisfy({ allows($0, port: port) }) else {
                throw FirewallError(layer: 3, target: "\(host):\(port)")
            }
        }
    }

    static func lookUp(_ host: String) async throws -> [IPAddress] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                #if canImport(Glibc)
                hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
                #else
                hints.ai_socktype = SOCK_STREAM
                #endif
                var list: UnsafeMutablePointer<addrinfo>?
                let result = getaddrinfo(host, nil, &hints, &list)
                defer { if let list { freeaddrinfo(list) } }
                guard result == 0 else {
                    return continuation.resume(throwing: HTTPTransportError(.cannotConnect, "cannot resolve \(host)"))
                }
                var out: [IPAddress] = []
                var next = list
                while let info = next?.pointee {
                    if info.ai_family == AF_INET, let address = info.ai_addr {
                        address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                            let bytes = withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }
                            if let ip = IPAddress(bytes: bytes), !out.contains(ip) { out.append(ip) }
                        }
                    } else if info.ai_family == AF_INET6, let address = info.ai_addr {
                        address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                            let bytes = withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                            if let ip = IPAddress(bytes: bytes), !out.contains(ip) { out.append(ip) }
                        }
                    }
                    next = info.ai_next
                }
                continuation.resume(returning: out)
            }
        }
    }
}

extension FirewallRules.Packet.Transport {
    var number: Int {
        switch self {
        case .any: INDIUM_FW_ANY
        case .tcp: INDIUM_FW_TCP
        case .udp: INDIUM_FW_UDP
        }
    }
}

/// Plugin requests behind the firewall. Redirects come back to the caller, which asks again, so every
/// hop is checked.
public struct FirewallTransport: HTTPTransport {
    private let direct: any HTTPTransport
    private let byAddress: (any HTTPTransport)?
    private let firewall: Firewall

    /// - Parameter byAddress: a transport that connects only to addresses the firewall allows, used
    ///   while rules look at addresses. Without one the name is resolved and checked first, which a
    ///   name server that changes its answer can get around.
    public init(_ direct: any HTTPTransport, byAddress: (any HTTPTransport)? = nil, firewall: Firewall = .shared) {
        self.direct = direct
        self.byAddress = byAddress
        self.firewall = firewall
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        switch firewall.screen(request.url) {
        case .refuse(let error): throw error
        case .allow: return try await direct.send(request)
        case .byAddress:
            if let byAddress { return try await byAddress.send(request) }
            try await firewall.check(request.url)
            return try await direct.send(request)
        }
    }
}
