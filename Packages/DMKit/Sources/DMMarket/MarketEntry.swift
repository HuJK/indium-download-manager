import DMCore
import Foundation

/// One plugin listed in a market index. Unknown JSON fields are ignored when decoding.
public struct MarketEntry: Codable, Hashable, Sendable, Identifiable {
    /// Where the bundle was built from: a git repository pinned to a full commit SHA.
    public struct Source: Codable, Hashable, Sendable {
        public var repo: String
        public var commit: String
        /// Subdirectory of the repository that holds the plugin; nil for the root.
        public var path: String?

        public init(repo: String, commit: String, path: String? = nil) {
            self.repo = repo
            self.commit = commit
            self.path = path
        }
    }

    /// How the store came by the bundle, and what that is worth (plan section 15, how a plugin is published).
    public struct Release: Codable, Hashable, Sendable {
        public enum Origin: String, Codable, Sendable {
            /// The store's CI built it from `source`: what is installed comes from that code.
            case build
            /// The author built it: it is what they released, unchanged; nobody checked it against the source.
            case prebuilt
        }

        /// Someone else rebuilt a prebuilt bundle from its source and got the same file.
        public struct Verification: Codable, Hashable, Sendable {
            public var by: String
            public init(by: String) { self.by = by }
        }

        public var origin: Origin
        public var closedSource: Bool
        public var verified: Verification?
        /// The author's SSH key ("ssh-ed25519 AAAA...") and the commit it signed (base64 of the commit
        /// object, which names the bundle). Always there for a plugin that can be installed.
        public var authorKey: String?
        public var commit: String?

        public init(origin: Origin, closedSource: Bool = false, verified: Verification? = nil,
                    authorKey: String? = nil, commit: String? = nil) {
            self.origin = origin
            self.closedSource = closedSource
            self.verified = verified
            self.authorKey = authorKey
            self.commit = commit
        }

        /// Anything unclear counts as the weaker claim.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            origin = (try c.decodeIfPresent(String.self, forKey: .origin)).flatMap(Origin.init(rawValue:)) ?? .prebuilt
            closedSource = try c.decodeIfPresent(Bool.self, forKey: .closedSource) ?? false
            verified = try c.decodeIfPresent(Verification.self, forKey: .verified)
            authorKey = try c.decodeIfPresent(String.self, forKey: .authorKey)
            commit = try c.decodeIfPresent(String.self, forKey: .commit)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(origin, forKey: .origin)
            if closedSource { try c.encode(true, forKey: .closedSource) }
            try c.encodeIfPresent(verified, forKey: .verified)
            try c.encodeIfPresent(authorKey, forKey: .authorKey)
            try c.encodeIfPresent(commit, forKey: .commit)
        }

        private enum CodingKeys: String, CodingKey { case origin, closedSource, verified, authorKey, commit }

        /// What is installed is known to come from the source.
        public var matchesSource: Bool { origin == .build || (verified != nil && !closedSource) }
    }

    /// The content-addressed bundle (uncompressed ustar) and the mirrors that serve it.
    public struct Bundle: Codable, Hashable, Sendable {
        public var sha256: String
        public var size: Int64
        public var urls: [String]

        public init(sha256: String, size: Int64, urls: [String]) {
            self.sha256 = sha256
            self.size = size
            self.urls = urls
        }
    }

    /// Local to the market; the full id is "<market.id>/<id>" (see `MarketIndex.fullID(of:)`).
    public var id: String
    public var name: String
    public var version: String
    public var summary: String
    public var description: String?
    public var author: String
    /// `MarketIcon`: "icons/<sha256>.png" and the like, next to the index.
    public var icon: String?
    public var homepage: String?
    public var envs: [String]
    /// "daemon": one program serves all of its tasks, so only a reviewer can tell whether it keeps to each task's
    /// firewall (user decision 2026-12-23). Left out for the rest.
    public var type: String?
    public var compat: String?
    public var minAppVersion: String?
    /// As in the plug-in's `plugin.json`.
    public var apiVersion: PluginAPIRange?
    /// The lowest version the market still allows. Versions below it are revoked: they cannot be
    /// installed again; copies already installed keep running with a warning (user decision
    /// 2026-12-21). `"inf"` (`PluginVersion.delisted`) delists the plugin: every version is revoked
    /// and the entry has no bundle. A plugin that has been listed once stays in the index for good,
    /// so the revocation keeps reaching apps that installed it.
    public var minimumVersion: String?
    /// Shown to users with the warning, e.g. "malicious script found". Only with `minimumVersion`.
    public var revocationReason: String?
    public var permissions: MarketJSON
    public var source: Source
    public var release: Release
    /// Nil only for a delisted plugin.
    public var bundle: Bundle?
    /// The language of the texts above, the one for users who read none of them, and the texts in the plugin's
    /// other languages (`PluginManifest`).
    public var language: String?
    public var defaultLanguage: String?
    public var locales: [String: Texts]?

    public struct Texts: Codable, Hashable, Sendable {
        public var name: String?
        public var summary: String?
        public var description: String?

        public init(name: String? = nil, summary: String? = nil, description: String? = nil) {
            self.name = name
            self.summary = summary
            self.description = description
        }
    }

    public init(id: String, name: String, version: String, summary: String, description: String? = nil,
                author: String, icon: String? = nil, homepage: String? = nil, envs: [String],
                compat: String? = nil, minAppVersion: String? = nil, minimumVersion: String? = nil,
                revocationReason: String? = nil,
                permissions: MarketJSON = .object([:]), source: Source,
                release: Release = Release(origin: .build), bundle: Bundle?) {
        self.id = id
        self.name = name
        self.version = version
        self.summary = summary
        self.description = description
        self.author = author
        self.icon = icon
        self.homepage = homepage
        self.envs = envs
        self.compat = compat
        self.minAppVersion = minAppVersion
        self.minimumVersion = minimumVersion
        self.revocationReason = revocationReason
        self.permissions = permissions
        self.source = source
        self.release = release
        self.bundle = bundle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decode(String.self, forKey: .version)
        summary = try c.decode(String.self, forKey: .summary)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        author = try c.decode(String.self, forKey: .author)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        homepage = try c.decodeIfPresent(String.self, forKey: .homepage)
        envs = try c.decode([String].self, forKey: .envs)
        type = try c.decodeIfPresent(String.self, forKey: .type)
        compat = try c.decodeIfPresent(String.self, forKey: .compat)
        minAppVersion = try c.decodeIfPresent(String.self, forKey: .minAppVersion)
        apiVersion = try c.decodeIfPresent(PluginAPIRange.self, forKey: .apiVersion)
        minimumVersion = try c.decodeIfPresent(String.self, forKey: .minimumVersion)
        revocationReason = try c.decodeIfPresent(String.self, forKey: .revocationReason)
        permissions = try c.decode(MarketJSON.self, forKey: .permissions)
        source = try c.decode(Source.self, forKey: .source)
        release = try c.decodeIfPresent(Release.self, forKey: .release) ?? Release(origin: .prebuilt)
        bundle = try c.decodeIfPresent(Bundle.self, forKey: .bundle)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        defaultLanguage = try c.decodeIfPresent(String.self, forKey: .defaultLanguage)
        locales = try c.decodeIfPresent([String: Texts].self, forKey: .locales)
    }

    /// The entry as this user reads it.
    public func localized(for preferred: [String] = Locale.appLanguages) -> MarketEntry {
        guard let chosen = LanguageTag.choose(for: preferred, source: language, fallback: defaultLanguage,
                                              translated: (locales ?? [:]).keys.sorted()), let texts = locales?[chosen] else { return self }
        var entry = self
        // The original stays findable (`allNames`).
        if let language, locales?[language] == nil { entry.locales?[language] = Texts(name: name, summary: summary, description: description) }
        if let name = texts.name, !name.isEmpty { entry.name = name }
        if let summary = texts.summary, !summary.isEmpty { entry.summary = summary }
        if let description = texts.description, !description.isEmpty { entry.description = description }
        return entry
    }

    /// The name and summary in every language, for the search.
    public var allNames: [String] {
        [name, summary] + (locales ?? [:]).values.flatMap { [$0.name, $0.summary].compactMap { $0 } }
    }

    /// Checks the author's signature on this very bundle.
    @discardableResult
    public func verifiedAuthorKey() throws -> AuthorKey {
        let key = try AuthorKey(openSSH: release.authorKey ?? "")
        guard let bundle, let commit = release.commit.flatMap({ Data(base64Encoded: $0) }) else { throw AuthorSignatureError.unsigned }
        try ReleaseCommit(raw: commit).verify(commit: source.commit, key: key, bundleSHA256: bundle.sha256)
        return key
    }

    /// `permissions` as the app reads them: the limit of what the plugin may do.
    public func reviewedPermissions() throws -> AreaPermissions {
        try AreaPermissions(reviewed: JSONEncoder().encode(permissions))
    }

    /// Every environment the plugin needs.
    public var requiredEnvs: Set<String> { Set(envs) }

    /// True when the app provides every required environment, is new enough and has a plug-in API it works with.
    public func canRun(availableEnvs: Set<String>, appVersion: String? = nil, apiVersion api: PluginAPIVersion = PluginAPI.version) -> Bool {
        guard requiredEnvs.isSubset(of: availableEnvs), compat != nil || (apiVersion ?? .first).contains(api) else { return false }
        guard let minimum = minAppVersion, let appVersion else { return true }
        return Self.compareVersions(appVersion, minimum) != .orderedAscending
    }

    /// Compares dotted numeric versions ("1.10" > "1.9"); missing components count as 0.
    public static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        PluginVersion.compare(lhs, rhs)
    }

    /// The market has pulled every version.
    public var isDelisted: Bool { minimumVersion == PluginVersion.delisted }

    /// True when the market no longer allows this version of the plugin.
    public func revokes(version: String) -> Bool { PluginVersion.isBelow(version, minimum: minimumVersion) }

    /// The listed version may be installed: it has a bundle and is not below the minimum version.
    public var isInstallable: Bool { bundle != nil && !revokes(version: version) }

    func validate() throws {
        func fail(_ reason: String) -> MarketError { .invalidIndex("plugin \"\(id)\": \(reason)") }
        guard MarketValidation.isValidID(id) else { throw fail("invalid id") }
        guard !name.isEmpty, !version.isEmpty else { throw fail("missing name or version") }
        guard MarketValidation.isLowerHex(source.commit, length: 40) else { throw fail("source.commit must be a 40-hex SHA") }
        if let minimumVersion, !PluginVersion.isValidMinimum(minimumVersion) {
            throw fail("minimumVersion must be \"inf\" or a version")
        }
        if let revocationReason, revocationReason.count > MarketValidation.maxRevocationReason {
            throw fail("revocationReason is too long")
        }
        guard let bundle else {
            guard isDelisted else { throw fail("bundle is missing") }
            return
        }
        guard MarketValidation.isLowerHex(bundle.sha256, length: 64) else { throw fail("bundle.sha256 must be 64 lowercase hex") }
        guard bundle.size >= 0 else { throw fail("negative bundle size") }
        guard !bundle.urls.isEmpty else { throw fail("bundle.urls is empty") }
        guard release.authorKey != nil, let commit = release.commit else { throw fail("its author's signature is missing") }
        guard commit.utf8.count <= ReleaseCommit.maxSize * 2 else { throw fail("release.commit is too large") }
    }
}
