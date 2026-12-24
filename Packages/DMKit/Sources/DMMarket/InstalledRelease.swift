import Foundation

/// What the app remembers about where an installed plugin came from (plan section 15), kept with the
/// plugin's state: who signed it, and whether it was built from its source. The store can offer
/// anything it likes; this is what an update is held against.
public struct InstalledRelease: Codable, Hashable, Sendable {
    public var version: String
    public var sha256: String
    public var origin: MarketEntry.Release.Origin
    public var closedSource: Bool
    public var verifiedBy: String?
    /// The author's key ("ssh-ed25519 AAAA...").
    public var authorKey: String

    /// Checks the author's signature on the entry's bundle; throws when it is not right.
    public init(_ entry: MarketEntry) throws {
        version = entry.version
        sha256 = entry.bundle?.sha256 ?? ""
        origin = entry.release.origin
        closedSource = entry.release.closedSource
        verifiedBy = entry.release.verified?.by
        authorKey = try entry.verifiedAuthorKey().openSSH
    }

    /// What is installed is known to come from the published source.
    public var matchesSource: Bool { origin == .build || (verifiedBy != nil && !closedSource) }

    /// "SHA256:...", as `ssh-keygen -l` prints it.
    public var authorFingerprint: String { (try? AuthorKey(openSSH: authorKey).fingerprint) ?? authorKey }

    public enum Refusal: Error, Equatable, Sendable {
        /// The new version is signed by someone else.
        case otherAuthor
        /// The author did sign it, but earlier: a store must not bring back an old version.
        case older(installed: String)
    }

    /// Whether `new` may replace this one.
    public func check(update new: InstalledRelease) throws {
        if new.authorKey != authorKey { throw Refusal.otherAuthor }
        if MarketEntry.compareVersions(new.version, version) == .orderedAscending { throw Refusal.older(installed: version) }
    }

    /// The update is worth less than what is installed: that takes the user's yes.
    public func isWeakened(by new: InstalledRelease) -> Bool {
        (matchesSource && !new.matchesSource) || (!closedSource && new.closedSource)
    }
}
