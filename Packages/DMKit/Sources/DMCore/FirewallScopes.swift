import CFirewall
import Foundation

/// Rule tables for one job of a program that connects by itself (CFirewall.h): a torrent, a container's task, an ed2k
/// file. One for each layer, all of which must allow.
public final class FirewallScopes: @unchecked Sendable {
    public static let shared = FirewallScopes()
    private let lock = NSLock()
    private var used: Set<Int32> = []

    /// Nil when there are none left: then the job must not run.
    public func take(_ layers: [FirewallRules]) -> [Int32]? {
        lock.withLock {
            let free = Array((INDIUM_FW_TASKS..<Int32(INDIUM_FW_SCOPES)).lazy.filter { !self.used.contains($0) }.prefix(layers.count))
            guard free.count == layers.count else { return nil }
            for (scope, rules) in zip(free, layers) { rules.fill(scope: scope) }
            used.formUnion(free)
            return free
        }
    }

    /// Nothing goes through them any more, until they are somebody else's.
    public func give(back scopes: [Int32]) {
        lock.withLock {
            for scope in scopes where used.remove(scope) != nil { indium_fw_set(scope, nil, 0, 0) }
        }
    }
}
