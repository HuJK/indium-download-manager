import DMCore
import Foundation

/// Builds index.json from a registry checkout and the bundles CI built for it.
public enum IndexBuilder {
    public struct Options: Sendable {
        public var market: MarketInfo
        public var serial: Int
        public var generatedAt: Date
        public var expiresIn: TimeInterval
        /// Where a bundle will be, in the order clients should try them: "{id}", "{version}" and
        /// "{sha256}" are filled in; one without any is a prefix for `<sha256>.tar`.
        public var bundleURLs: [String]
        /// Leave out plugins whose bundle is missing instead of failing.
        public var skipMissingBundles: Bool
        /// The index file's name in `output`: one site can publish several signed lists
        /// (the official market's `store.json` and `full.json`).
        public var indexName: String
        /// The index currently published for this market. When given, every plugin it lists must
        /// still be in the registry (plugins leave by `minimumVersion: "inf"`, never by deletion,
        /// so apps keep learning that they were pulled) and the serial must be higher.
        /// A published version never changes: same version, same file.
        public var previous: MarketIndex?
        /// What the list takes (`market.json`).
        public var policy: ListPolicy

        public init(market: MarketInfo, serial: Int, generatedAt: Date = Date(), expiresIn: TimeInterval = 30 * 86400,
                    bundleURLs: [String], skipMissingBundles: Bool = false, indexName: String = "index.json",
                    previous: MarketIndex? = nil, policy: ListPolicy = ListPolicy()) {
            self.market = market
            self.serial = serial
            self.generatedAt = generatedAt
            self.expiresIn = expiresIn
            self.bundleURLs = bundleURLs
            self.skipMissingBundles = skipMissingBundles
            self.indexName = indexName
            self.previous = previous
            self.policy = policy
        }
    }

    /// Reads `registry/plugins/*.json`, the bundles CI got for them (`bundles/<id>.tar`) and their release
    /// commits (`bundles/<id>.commit`), copies the bundles to `output/bundles/<sha256>.tar` and the plugins' pictures to
    /// `output/icons/`, and writes the index. Delisted plugins (`minimumVersion: "inf"`) are listed without a bundle.
    @discardableResult
    public static func build(registry: URL, bundles: URL, output: URL, options: Options,
                             log: (String) -> Void = { _ in }) throws -> MarketIndex {
        guard !options.bundleURLs.isEmpty else { throw MarketError.fileSystem("at least one bundle URL is required") }
        if let previous = options.previous {
            guard previous.market.id == options.market.id else {
                throw MarketError.marketMismatch(expected: options.market.id, found: previous.market.id)
            }
            guard options.serial > previous.serial else {
                throw MarketError.fileSystem("serial \(options.serial) is not higher than the published serial \(previous.serial)")
            }
        }
        let bundleOutput = output.appendingPathComponent("bundles", isDirectory: true)
        try createDirectory(bundleOutput)

        var plugins: [MarketEntry] = []
        for file in try registryFiles(registry.appendingPathComponent("plugins", isDirectory: true)) {
            let entry = try RegistryEntry.load(from: file)
            let published = options.previous?.entry(id: entry.id)
            if entry.isDelisted {
                plugins.append(delisted(entry, published: published))
                log("\(entry.id): delisted, no bundle")
                continue
            }
            try options.policy.check(entry)
            let tarURL = bundles.appendingPathComponent("\(entry.id).tar")
            guard let data = try? Data(contentsOf: tarURL) else {
                if options.skipMissingBundles {
                    log("skip \(entry.id): no bundle at \(tarURL.path)")
                    continue
                }
                throw MarketError.fileSystem("missing bundle for \(entry.id): \(tarURL.path)")
            }
            let listed = try self.entry(entry, bundle: data, commitFile: bundles.appendingPathComponent("\(entry.id).commit"),
                                        options: options, published: published)
            let sha256 = Digest.sha256Hex(data)
            let target = bundleOutput.appendingPathComponent("\(sha256).tar")
            if !FileManager.default.fileExists(atPath: target.path) { try write(data, to: target) }
            if let name = listed.icon, let picture = RegistryEntry.icon(try TarArchive.read(data, limits: options.policy.archiveLimits)) {
                try createDirectory(output.appendingPathComponent("icons", isDirectory: true))
                try write(picture, to: output.appendingPathComponent(name))
            }
            plugins.append(listed)
            log("\(entry.id)@\(listed.version) \(entry.origin.rawValue) sha256=\(sha256) size=\(data.count)")
        }

        if let previous = options.previous {
            let listed = Set(plugins.map(\.id))
            if let removed = previous.plugins.map(\.id).sorted().first(where: { !listed.contains($0) }) {
                throw MarketError.invalidRegistryEntry(
                    file: "plugins/\(removed).json",
                    reason: "is in the published index but missing now (or its bundle failed to build); a plugin that "
                        + "has been listed stays for good: set \"minimumVersion\": \"inf\" to delist it")
            }
        }

        // Whole seconds, so the JSON round-trips exactly.
        let generatedAt = Date(timeIntervalSince1970: options.generatedAt.timeIntervalSince1970.rounded(.down))
        let index = MarketIndex(
            market: options.market, serial: options.serial, generatedAt: generatedAt,
            expiresAt: generatedAt.addingTimeInterval(options.expiresIn.rounded(.down)),
            plugins: plugins.sorted { $0.id < $1.id })
        try index.validate()
        // As the app will: the author's signature is on the file that is published.
        for entry in index.plugins where entry.bundle != nil { try entry.verifiedAuthorKey() }
        try write(try index.encoded(), to: output.appendingPathComponent(options.indexName))
        return index
    }

    /// The index entry for one plugin: its author's signature on the bundle checked, and nothing about the
    /// published version changed.
    public static func entry(_ entry: RegistryEntry, bundle data: Data, commitFile: URL, options: Options,
                             published: MarketEntry?) throws -> MarketEntry {
        func fail(_ reason: String) -> MarketError { .invalidRegistryEntry(file: "\(entry.id).json", reason: reason) }
        guard let raw = try? Data(contentsOf: commitFile) else { throw fail("the release commit \(entry.commit) is missing") }
        let commit: ReleaseCommit
        do { commit = try ReleaseCommit(raw: raw) } catch { throw fail(error.localizedDescription) }
        var listed = try entry.marketEntry(bundle: data, urls: [], commit: commit, limits: options.policy.archiveLimits)
        let sha256 = Digest.sha256Hex(data)
        listed.bundle?.urls = options.bundleURLs.map { pattern in
            let name = pattern.contains("{") ? pattern : (pattern.hasSuffix("/") ? pattern : pattern + "/") + "{sha256}.tar"
            return name.replacingOccurrences(of: "{sha256}", with: sha256).replacingOccurrences(of: "{id}", with: entry.id)
                .replacingOccurrences(of: "{version}", with: listed.version)
        }
        guard let published else { return listed }
        if let bundle = published.bundle, published.version == listed.version, bundle.sha256 != sha256 {
            throw fail("version \(listed.version) is published as \(bundle.sha256), this is \(sha256): a version never changes, so raise it")
        }
        if MarketEntry.compareVersions(listed.version, published.version) == .orderedAscending {
            throw fail("version \(listed.version) is older than the published \(published.version)")
        }
        if let key = published.release.authorKey, key != listed.release.authorKey {
            throw fail("the plugin was published with another author key; installed copies refuse updates signed by a new one. "
                + "A lost key means a new plugin id")
        }
        return listed
    }

    /// A delisted plugin as it was, without its file: people who have it still see what it is.
    private static func delisted(_ entry: RegistryEntry, published: MarketEntry?) -> MarketEntry {
        var listed = published ?? MarketEntry(id: entry.id, name: entry.port?.name ?? entry.id, version: "0", summary: "", author: "",
                                              envs: [], source: entry.source, bundle: nil)
        listed.bundle = nil
        listed.icon = nil
        listed.minimumVersion = entry.minimumVersion
        listed.revocationReason = entry.revocationReason
        return listed
    }

    /// Whether the published bundle can be used again instead of building or downloading it: the entry
    /// still points at the same release. The weekly re-signing must not ship something nobody reviewed.
    public static func canReuse(_ published: MarketEntry?, for entry: RegistryEntry) -> Bool {
        guard let published, published.bundle != nil else { return false }
        return published.source == entry.source && published.release.origin == entry.origin
            && published.release.authorKey == (try? AuthorKey(openSSH: entry.authorKey ?? "").openSSH)
    }

    private static func registryFiles(_ directory: URL) throws -> [URL] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw MarketError.fileSystem("Cannot list \(directory.path): \(error.localizedDescription)")
        }
        return names.filter { $0.hasSuffix(".json") }.sorted().map { directory.appendingPathComponent($0) }
    }

    private static func createDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw MarketError.fileSystem("Cannot create \(url.path): \(error.localizedDescription)")
        }
    }

    private static func write(_ data: Data, to url: URL) throws {
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw MarketError.fileSystem("Cannot write \(url.path): \(error.localizedDescription)")
        }
    }
}
