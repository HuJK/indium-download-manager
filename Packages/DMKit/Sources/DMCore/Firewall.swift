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

    public var errorDescription: String? { L("The firewall blocked the connection to \(target) (L\(layer) rule)") }
}

/// The app's own firewall, asked about every connection together with the `NetworkPolicy` of whoever makes
/// it (its plugin's rules, its task's). Each kind of connection asks at its own place:
/// - by name before resolving (`screen`): `fetch`, the browser proxy, downloads, the Linux environment's name server;
/// - by address before connecting (`allows`, or `indium_fw_check` from C): the browser proxy and the tunnel for
///   `fetch`, the Linux environment's sockets, libtorrent's sockets.
public final class Firewall: @unchecked Sendable {
    public static let shared = Firewall()
    public typealias Verdict = NetworkPolicy.Verdict

    private let lock = NSLock()
    private var rules = FirewallRules()
    private var custom = false

    public init() {}

    /// Puts rules in force. `fixed` come first and are not the user's to change.
    public func apply(_ rules: FirewallRules, fixed: [FirewallRules.Packet] = []) {
        let all = rules.after(FirewallRules(packets: fixed))
        lock.withLock {
            self.rules = all
            custom = !rules.isEmpty
            // The table is the process's: only the shared firewall fills it.
            if self === Firewall.shared { all.fill(scope: 0) }
        }
    }

    /// Whether the user made rules. The fixed one alone does not count: what it blocks can be told
    /// from the port, so nothing has to take a detour for it.
    public var hasCustomRules: Bool { lock.withLock { custom } }

    /// The app's rules on top of `policy`.
    private func stack(_ policy: NetworkPolicy?) -> NetworkPolicy {
        NetworkPolicy(layers: [lock.withLock { rules }] + (policy?.layers ?? []))
    }

    /// Whether a host name may be used, as far as that can be told from the name. Addresses are not names:
    /// the L3 rules decide about them.
    public func allows(name: String, within policy: NetworkPolicy? = nil) -> Bool {
        stack(policy).layers.allSatisfy { $0.action(name: name) != .drop }
    }

    public func allows(_ address: IPAddress, port: UInt16, transport: FirewallRules.Packet.Transport = .tcp,
                       direction: FirewallRules.Packet.Direction = .outbound, name: String? = nil, within policy: NetworkPolicy? = nil) -> Bool {
        stack(policy).allows(address, port: port, transport: transport, direction: direction, name: name)
    }

    public func screen(host: String, port: UInt16, transport: FirewallRules.Packet.Transport = .tcp, within policy: NetworkPolicy? = nil) -> Verdict {
        stack(policy).screen(host: host, port: port, transport: transport)
    }

    public func screen(_ url: URL, within policy: NetworkPolicy? = nil, proxied: Bool = false) -> Verdict { stack(policy).screen(url, proxied: proxied) }

    /// Resolves a name and keeps the addresses the rules allow; throws `FirewallError` when none is left.
    public func resolve(_ host: String, port: UInt16, within policy: NetworkPolicy? = nil) async throws -> [IPAddress] {
        let addresses = try await Self.lookUp(host), stack = stack(policy)
        let allowed = addresses.filter { stack.allows($0, port: port, name: host) }
        guard !allowed.isEmpty else { throw FirewallError(layer: 3, target: "\(host):\(port)") }
        return allowed
    }

    /// For a connection someone else makes (the system's background downloads): checked once, before
    /// it starts. Every address the name has must be allowed, because the system picks one itself.
    public func check(_ url: URL, within policy: NetworkPolicy? = nil) async throws {
        switch screen(url, within: policy) {
        case .allow: return
        case .refuse(let error): throw error
        case .byAddress:
            guard let host = url.host else { return }
            let port = NetworkPolicy.port(of: url), stack = stack(policy)
            // A name that does not resolve fails by itself, with the system's own message.
            guard let addresses = try? await Self.lookUp(host) else { return }
            guard addresses.allSatisfy({ stack.allows($0, port: port, name: host) }) else {
                throw FirewallError(layer: 3, target: "\(host):\(port)")
            }
        }
    }

    #if os(Windows)
    /// Windows looks nothing up, and has no sockets, before a program says that it uses them.
    package static let beginSockets: Void = {
        var about = WSADATA()
        _ = WSAStartup(0x0202, &about)
    }()
    #endif

    package static func lookUp(_ host: String) async throws -> [IPAddress] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                #if os(Windows)
                Self.beginSockets
                #endif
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

public extension FirewallRules {
    /// Makes this the table C code asks as `scope` (CFirewall.h): 0 is the app's, a Linux container's number
    /// its plugin's. The names a plugin may use are not in it: the addresses found for them are told apart
    /// (`indium_fw_learn`).
    func fill(scope: Int32) {
        let table = packets.flatMap { rule in rule.endpoints.map { Self.entry(rule, $0) } }
        indium_fw_set(scope, table, table.count, fallback == .allow ? 1 : 0)
    }

    private static func entry(_ rule: Packet, _ endpoint: FirewallEndpoint) -> indium_fw_rule {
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
}

public extension IPAddress {
    /// A name this scope's rules allow has this address: connections to it count as made to the name.
    func learn(scope: Int32, seconds: Int32) { indium_fw_learn(scope, isIPv6 ? 6 : 4, bytes, seconds) }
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
        switch firewall.screen(request.url, within: request.policy, proxied: request.connection?.proxyEndpoint != nil) {
        case .refuse(let error): throw error
        case .allow: return try await direct.send(request)
        case .byAddress:
            if let byAddress { return try await byAddress.send(request) }
            try await firewall.check(request.url, within: request.policy)
            return try await direct.send(request)
        }
    }
}
