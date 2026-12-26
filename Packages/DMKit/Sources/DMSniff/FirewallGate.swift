import DMCore
import Foundation

/// The firewall as the local proxies ask it: names first (L4), then the addresses a name has (L3).
/// With no rule about addresses the system connects by name, as before.
public struct FirewallGate: WebProxyGate {
    private let firewall: Firewall
    private let policy: @Sendable (Int) -> NetworkPolicy?

    /// - Parameter policy: the rules of whoever a client of the proxy (its uid) is, besides the app's own.
    public init(_ firewall: Firewall = .shared, policy: @escaping @Sendable (Int) -> NetworkPolicy? = { _ in nil }) {
        self.firewall = firewall
        self.policy = policy
    }

    public func addresses(for host: String, port: UInt16, uid: Int) async throws -> [String]? {
        let policy = policy(uid)
        do {
            switch firewall.screen(host: host, port: port, within: policy) {
            case .allow: return nil
            case .refuse(let error): throw error
            case .byAddress: return try await firewall.resolve(host, port: port, within: policy).map(\.description)
            }
        } catch let error as FirewallError {
            throw WebProxyRefused(error.localizedDescription)
        }
    }
}
