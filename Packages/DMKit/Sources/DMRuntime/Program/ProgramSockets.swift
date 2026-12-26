import DMCore
import Foundation

/// The raw sockets of a program in this process (a script, a WebAssembly component): what they may be used for. In the
/// Linux environment the system calls ask the same firewall (CFirewall.h).
package final class ProgramSockets: @unchecked Sendable {
    package enum Use: String, Sendable {
        case tcpBind, tcpListen, tcpAccept, tcpConnect, udpBind, udpSend, udpReceive
        var transport: FirewallRules.Packet.Transport { rawValue.hasPrefix("tcp") ? .tcp : .udp }
    }

    private let permissions: AreaPermissions
    private let firewall: Firewall
    /// The program's, with those of a task it names.
    private let policy: @Sendable (UUID?) throws -> NetworkPolicy
    private let lock = NSLock()
    /// The names that were looked up, by their addresses: a connection to one counts as made to the name.
    private var names: [IPAddress: Set<String>] = [:]
    /// Whom the program sent datagrams to: their answers come in without a rule.
    private var partners: Set<Partner> = []
    private struct Partner: Hashable { var address: IPAddress, port: UInt16 }

    package init(_ permissions: AreaPermissions, policy: @escaping @Sendable (UUID?) throws -> NetworkPolicy, firewall: Firewall = .shared) {
        self.permissions = permissions
        self.policy = policy
        self.firewall = firewall
    }

    /// The addresses of a name the rules let it use.
    package func resolve(_ name: String, for task: UUID? = nil) async throws -> [IPAddress] {
        try declared()
        if let address = IPAddress(name) { return [address] }
        let policy = try policy(task)
        guard firewall.allows(name: name, within: nil), policy.mayLookUp(name) else { throw JSHostError("NotAllowedError", "network permission denied: \(name)") }
        let found: [IPAddress]
        do { found = try await Firewall.lookUp(name) } catch { throw JSHostError("NotFoundError", error.localizedDescription) }
        lock.withLock { for address in found { names[address, default: []].insert(name.lowercased()) } }
        return found
    }

    package func allows(_ use: Use, _ address: IPAddress, port: UInt16, for task: UUID? = nil) throws -> Bool {
        guard permissions.sockets.contains(use.transport == .tcp ? "tcp" : "udp") else { return false }
        let policy = try policy(task)
        switch use {
        // Nothing goes out or comes in by that alone.
        case .tcpBind, .udpBind: return true
        case .tcpListen: return permissions.sockets.contains("listen")
        case .tcpAccept, .udpReceive:
            if use == .udpReceive, lock.withLock({ partners.contains(Partner(address: address, port: port)) }) { return true }
            return permissions.sockets.contains("listen") && firewall.allows(address, port: port, transport: use.transport, direction: .inbound, within: policy)
        case .tcpConnect, .udpSend:
            let known = lock.withLock { names[address] } ?? []
            let isAllowed = ([nil] + known.map { $0 }).contains { firewall.allows(address, port: port, transport: use.transport, name: $0, within: policy) }
            if isAllowed, use == .udpSend { lock.withLock { _ = partners.insert(Partner(address: address, port: port)) } }
            return isAllowed
        }
    }

    package func declared() throws {
        guard permissions.sockets.contains(where: { $0 == "tcp" || $0 == "udp" }) else {
            throw JSHostError("NotAllowedError", "this plugin did not declare permissions.sockets")
        }
    }
}
