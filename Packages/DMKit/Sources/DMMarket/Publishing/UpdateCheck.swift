import DMCore
import Foundation

/// Whether an update may go in without a person looking (a list's `autoApprove`): the same author, the
/// same way in, and nothing more than people already agreed to.
public enum UpdateCheck {
    /// Reasons why someone has to look; empty: none.
    /// - Parameters:
    ///   - old, new: the registry file before and after the pull request.
    ///   - published: the plugin in the index that is out there now.
    ///   - candidate: what the index would say (its signature is checked already).
    public static func reasons(old: RegistryEntry, new: RegistryEntry, published: MarketEntry?, candidate: MarketEntry) -> [String] {
        guard let published, published.bundle != nil else { return ["the plugin is not published yet"] }
        var out: [String] = []
        // Only the pointer to the release may move; everything else in the file is the store's business.
        var moved = old
        moved.commit = new.commit
        moved.prebuilt = new.prebuilt
        if moved != new { out.append("more than the commit and the file's address changed") }
        if old.prebuilt == nil, new.prebuilt != nil { out.append("it was built from source and is prebuilt now") }
        if candidate.release.authorKey != published.release.authorKey { out.append("another author key") }
        if MarketEntry.compareVersions(candidate.version, published.version) != .orderedDescending { out.append("the version is not newer") }
        do {
            let more = try candidate.reviewedPermissions().beyond(published.reviewedPermissions())
            if !more.isEmpty { out.append("it asks for more: " + more.joined(separator: "; ")) }
        } catch {
            out.append("its permissions cannot be compared")
        }
        if candidate.type == "daemon" { out.append("a daemon: whether it keeps to each task's firewall can only be read in its code") }
        let envs = Set(candidate.envs).subtracting(published.envs)
        if !envs.isEmpty { out.append("new environments: " + envs.sorted().joined(separator: ", ")) }
        return out
    }
}
