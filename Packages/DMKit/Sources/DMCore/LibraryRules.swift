import CFirewall
import Foundation
#if canImport(WinSDK)
import WinSDK
#elseif canImport(Android)
import Android
#endif

/// The firewalls a library that connects by itself goes through (libtorrent, njMule): the app's, the engine's own (a
/// scope of its own, `CFirewall.h`), and those of its single jobs. Its lookups do not say which job they are for, so an
/// address counts as found for every job whose rules allow the name.
public final class LibraryRules: @unchecked Sendable {
    private let scope: Int32
    private let lock = NSLock()
    private var engine = FirewallRules()
    private var jobs: [[Int32]: NetworkPolicy] = [:]

    public init(scope: Int32) { self.scope = scope }

    /// The user's rules for the engine as a whole.
    public func apply(_ rules: FirewallRules) {
        lock.withLock { engine = rules }
        rules.fill(scope: scope)
    }

    // MARK: Single jobs

    /// Scopes for a job's own rules; empty for none, nil when there are no more.
    public func take(_ rules: [FirewallRules]) -> [Int32]? {
        guard !rules.isEmpty, let scopes = FirewallScopes.shared.take(rules) else { return rules.isEmpty ? [] : nil }
        lock.withLock { jobs[scopes] = NetworkPolicy(layers: rules) }
        return scopes
    }

    public func give(back scopes: [Int32]) {
        guard !scopes.isEmpty else { return }
        lock.withLock { jobs[scopes] = nil }
        FirewallScopes.shared.give(back: scopes)
    }

    /// The rules behind some scopes; without them nothing goes through.
    public func policy(of scopes: [Int32]) -> NetworkPolicy { lock.withLock { jobs[scopes] } ?? .denyAll }

    // MARK: Names (the gate's hooks)

    public func mayLookUp(_ name: String) -> Bool {
        let engine = lock.withLock { self.engine }
        return Firewall.shared.allows(name: name) && NetworkPolicy(layers: [engine]).mayLookUp(name)
    }

    public func found(_ name: String, _ address: UnsafePointer<sockaddr>) {
        let bytes: [UInt8]
        switch Int32(address.pointee.sa_family) {
        case AF_INET: bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
        case AF_INET6: bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
        default: return
        }
        guard let ip = IPAddress(bytes: bytes) else { return }
        let (engine, jobs) = lock.withLock { (self.engine, self.jobs) }
        // getaddrinfo does not say for how long; the libraries ask again long before this.
        let seconds: Int32 = 6 * 3600
        if NetworkPolicy(layers: [engine]).names(name) { ip.learn(scope: scope, seconds: seconds) }
        for (scopes, policy) in jobs where policy.names(name) { scopes.forEach { ip.learn(scope: $0, seconds: seconds) } }
    }
}

extension NetworkPolicy {
    /// Whether an address written as text may be used: "udp://tracker.example:6969/announce" counts by its host and port.
    public func allows(link: String) -> Bool {
        guard let parts = URLComponents(string: link), let host = parts.host, !host.isEmpty else { return false }
        let scheme = parts.scheme?.lowercased()
        let port = parts.port.flatMap { UInt16(exactly: $0) } ?? (["https", "wss"].contains(scheme ?? "") ? 443 : 80)
        if case .refuse = screen(host: host, port: port, transport: scheme == "udp" ? .udp : .tcp) { return false }
        return true
    }
}
