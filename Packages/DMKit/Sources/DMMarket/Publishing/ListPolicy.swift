import Foundation

/// What one of the store's lists takes (`market.json`, `lists[]`): stores that use this template decide
/// for themselves (user decision 2026-12-22). Left out: only plugins the store builds from source.
public struct ListPolicy: Hashable, Sendable {
    /// `"accepts"`: "build", "prebuilt" or both.
    public var accepts: Set<MarketEntry.Release.Origin>
    /// `"prebuiltNeedsSource"`: a prebuilt plugin must name its public source (nobody checks that it matches).
    public var prebuiltNeedsSource: Bool
    /// `"autoApprove"`: updates that ask for nothing new are merged without a person (`UpdateCheck`).
    public var autoApprove: Bool
    /// `"maxBundleMiB"`: at most what the app takes (`TarArchive.Limits.app`).
    public var maxBundleSize: Int64

    public init(accepts: Set<MarketEntry.Release.Origin> = [.build], prebuiltNeedsSource: Bool = false, autoApprove: Bool = false,
                maxBundleSize: Int64 = TarArchive.Limits.default.maxArchiveSize) {
        self.accepts = accepts
        self.prebuiltNeedsSource = prebuiltNeedsSource
        self.autoApprove = autoApprove
        self.maxBundleSize = maxBundleSize
    }

    public var archiveLimits: TarArchive.Limits { .init(maxArchiveSize: maxBundleSize) }

    /// The list called `name` in a store's market.json.
    public static func load(from file: URL, list name: String) throws -> ListPolicy {
        struct Config: Decodable {
            struct List: Decodable {
                var name: String
                var accepts: [String]?
                var prebuiltNeedsSource: Bool?
                var autoApprove: Bool?
                var maxBundleMiB: Int?
            }
            var lists: [List]
        }
        func fail(_ reason: String) -> MarketError { .invalidRegistryEntry(file: file.lastPathComponent, reason: reason) }
        let config: Config
        do {
            config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: file))
        } catch {
            throw fail(String(describing: error))
        }
        guard let list = config.lists.first(where: { $0.name == name }) else { throw fail("no list named \"\(name)\"") }
        var policy = ListPolicy()
        if let accepts = list.accepts {
            policy.accepts = Set(try accepts.map {
                guard let origin = MarketEntry.Release.Origin(rawValue: $0) else { throw fail("accepts: \"build\" or \"prebuilt\", not \"\($0)\"") }
                return origin
            })
            guard !policy.accepts.isEmpty else { throw fail("accepts must not be empty") }
        }
        policy.prebuiltNeedsSource = list.prebuiltNeedsSource ?? false
        policy.autoApprove = list.autoApprove ?? false
        if let size = list.maxBundleMiB {
            let most = Int(TarArchive.Limits.app.maxArchiveSize >> 20)
            guard (1...most).contains(size) else { throw fail("maxBundleMiB must be 1 to \(most) (the most the app takes)") }
            policy.maxBundleSize = Int64(size) << 20
        }
        return policy
    }

    public func check(_ entry: RegistryEntry) throws {
        func fail(_ reason: String) -> MarketError { .invalidRegistryEntry(file: "\(entry.id).json", reason: reason) }
        guard accepts.contains(entry.origin) else {
            throw fail(entry.origin == .prebuilt ? "this list only takes plugins it can build from source (market.json \"accepts\")"
                : "this list only takes prebuilt bundles (market.json \"accepts\")")
        }
        if prebuiltNeedsSource, entry.closedSource == true {
            throw fail("this list does not take closed source plugins (market.json \"prebuiltNeedsSource\")")
        }
    }
}
