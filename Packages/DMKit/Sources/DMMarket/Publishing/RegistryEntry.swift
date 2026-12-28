import DMCore
import Foundation

/// One `lists/<list>/plugins/<id>.json` in a store's repository: where a plugin's release is. An author's
/// pull request adds this file, or changes `commit` for the next version (plan section 15). Everything
/// people see (name, version, permissions) is read from the plugin itself, so it is written only once.
public struct RegistryEntry: Hashable, Sendable {
    /// The file's name.
    public var id: String
    /// The author's repository. For a closed source plugin: the public one its releases are in.
    public var repo: String
    /// The signed release commit (`ReleaseCommit`), a full SHA.
    public var commit: String
    /// Subdirectory of the repository that holds the plugin; nil for the root.
    public var path: String?
    /// The author's SSH release key. Once published it stays: apps refuse updates signed by another.
    public var authorKey: String?
    /// Where the author put the bundle they built. The store downloads it, never runs it, and
    /// publishes exactly that file; its hash is in the signed commit.
    public var prebuilt: String?
    /// The source is not public (only with `prebuilt`).
    public var closedSource: Bool?
    /// Someone rebuilt a prebuilt bundle and got the same file.
    public var verified: Verified?
    /// See `MarketEntry.minimumVersion`: raise it to revoke older versions, "inf" to delist.
    /// Delisting is how a plugin leaves the market; its file is never deleted.
    public var minimumVersion: String?
    /// Why (shown to users with the warning), e.g. "malicious script found"; only with `minimumVersion`.
    public var revocationReason: String?
    /// For someone else's extension that has no `plugin.json` of ours.
    public var port: Port?

    public struct Verified: Codable, Hashable, Sendable {
        /// Which file, so the claim does not carry over to the next version.
        public var sha256: String
        public var by: String

        public init(sha256: String, by: String) {
            self.sha256 = sha256
            self.by = by
        }
    }

    /// What the store adds to a Gopeed extension or a userscript, whose own files stay as they are.
    public struct Port: Codable, Hashable, Sendable {
        /// "gopeed@2" or "userscript@1".
        public var compat: String
        public var permissions: MarketJSON
        /// In place of what the extension says about itself.
        public var name: String?
        public var summary: String?
        public var author: String?
        public var homepage: String?
        public var minAppVersion: String?
        /// In place of an `indium-build.json` in the repository.
        public var build: BuildRecipe?
        /// A userscript's `@require` / `@resource` files: URL as written in the script -> sha256 (hex) of
        /// the file the reviewer saw. The publish build refuses a file that is not pinned here or by its
        /// own `#sha256=` (`UserscriptPacker`).
        public var pins: [String: String]?
        /// The language of the texts (the extension's own and those above), the one for users who read none of
        /// the plugin's, and translations: as in `plugin.json` and `locales/<language>.json`.
        public var language: String?
        public var defaultLanguage: String?
        public var locales: [String: PluginTexts]?

        public init(compat: String, permissions: MarketJSON, name: String? = nil, summary: String? = nil, author: String? = nil,
                    homepage: String? = nil, minAppVersion: String? = nil, build: BuildRecipe? = nil, pins: [String: String]? = nil) {
            self.compat = compat
            self.permissions = permissions
            self.name = name
            self.summary = summary
            self.author = author
            self.homepage = homepage
            self.minAppVersion = minAppVersion
            self.build = build
            self.pins = pins
        }
    }

    public init(id: String, repo: String, commit: String, path: String? = nil, authorKey: String?, prebuilt: String? = nil,
                closedSource: Bool? = nil, port: Port? = nil) {
        self.id = id
        self.repo = repo
        self.commit = commit
        self.path = path
        self.authorKey = authorKey
        self.prebuilt = prebuilt
        self.closedSource = closedSource
        self.port = port
    }

    public var isUserscript: Bool { port?.compat == UserscriptConversion.compat }
    public var source: MarketEntry.Source { .init(repo: repo, commit: commit, path: path) }
    /// The way in: built here from source, or by the author.
    public var origin: MarketEntry.Release.Origin { prebuilt == nil ? .build : .prebuilt }
    /// The plugin is delisted: no bundle is built or published for it.
    public var isDelisted: Bool { minimumVersion == PluginVersion.delisted }

    // MARK: Reading

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case repo, commit, path, authorKey, prebuilt, closedSource, verified, minimumVersion, revocationReason, port
    }

    /// Loads and validates a registry file.
    public static func load(from url: URL) throws -> RegistryEntry {
        let file = url.lastPathComponent
        let entry: RegistryEntry
        do {
            let data = try Data(contentsOf: url)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            // A misspelt "closedSource" or "minimumVersion" must not pass in silence.
            let known = Set(CodingKeys.allCases.map(\.rawValue)).union(["$schema", "_comment"])
            if let unknown = object.keys.sorted().first(where: { !known.contains($0) }) {
                throw MarketError.invalidRegistryEntry(file: file, reason: "unknown key \"\(unknown)\"")
            }
            entry = try decode(data, id: String(file.dropLast(file.hasSuffix(".json") ? 5 : 0)))
        } catch let error as MarketError {
            throw error
        } catch {
            throw MarketError.invalidRegistryEntry(file: file, reason: String(describing: error))
        }
        try entry.validate(file: file)
        return entry
    }

    static func decode(_ data: Data, id: String) throws -> RegistryEntry {
        struct File: Decodable {
            var entry: RegistryEntry
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                entry = RegistryEntry(id: "", repo: try c.decode(String.self, forKey: .repo), commit: try c.decode(String.self, forKey: .commit),
                                      path: try c.decodeIfPresent(String.self, forKey: .path),
                                      authorKey: try c.decodeIfPresent(String.self, forKey: .authorKey),
                                      prebuilt: try c.decodeIfPresent(String.self, forKey: .prebuilt),
                                      closedSource: try c.decodeIfPresent(Bool.self, forKey: .closedSource),
                                      port: try c.decodeIfPresent(Port.self, forKey: .port))
                entry.verified = try c.decodeIfPresent(Verified.self, forKey: .verified)
                entry.minimumVersion = try c.decodeIfPresent(String.self, forKey: .minimumVersion)
                entry.revocationReason = try c.decodeIfPresent(String.self, forKey: .revocationReason)
            }
        }
        var entry = try JSONDecoder().decode(File.self, from: data).entry
        entry.id = id
        return entry
    }

    /// The file's content, as `market-tool release` writes it.
    public func encoded() throws -> Data {
        struct File: Encodable {
            var entry: RegistryEntry
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(entry.repo, forKey: .repo)
                try c.encode(entry.commit, forKey: .commit)
                try c.encodeIfPresent(entry.path, forKey: .path)
                try c.encodeIfPresent(entry.authorKey, forKey: .authorKey)
                try c.encodeIfPresent(entry.prebuilt, forKey: .prebuilt)
                try c.encodeIfPresent(entry.closedSource, forKey: .closedSource)
                try c.encodeIfPresent(entry.verified, forKey: .verified)
                try c.encodeIfPresent(entry.minimumVersion, forKey: .minimumVersion)
                try c.encodeIfPresent(entry.revocationReason, forKey: .revocationReason)
                try c.encodeIfPresent(entry.port, forKey: .port)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(File(entry: self)) + Data("\n".utf8)
    }

    public func validate(file: String) throws {
        func check(_ condition: Bool, _ reason: String) throws {
            if !condition { throw MarketError.invalidRegistryEntry(file: file, reason: reason) }
        }
        try check(MarketValidation.isValidID(id), "the file name is the plugin's id: 1-64 chars of [a-z0-9._-]")
        try check(MarketValidation.isHTTPS(repo), "repo must be an https URL")
        try check(MarketValidation.isLowerHex(commit, length: 40), "commit must be a full 40-hex commit SHA (tags and branches can move)")
        try check(path.map(MarketValidation.isSafeRelativePath) ?? true, "path must be a relative path")
        try check(minimumVersion.map(PluginVersion.isValidMinimum) ?? true, "minimumVersion must be \"inf\" or a version")
        if let revocationReason {
            try check(minimumVersion != nil, "revocationReason needs minimumVersion")
            try check(!revocationReason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      && revocationReason.count <= MarketValidation.maxRevocationReason,
                      "revocationReason must be 1-\(MarketValidation.maxRevocationReason) characters")
        }
        guard !isDelisted else { return } // whatever else it says no longer matters
        try check(authorKey.map { (try? AuthorKey(openSSH: $0)) != nil } ?? false,
                  "authorKey must be the SSH Ed25519 public key the release commit is signed with (\"ssh-ed25519 AAAA...\")")
        if let prebuilt {
            try check(MarketValidation.isHTTPS(prebuilt), "prebuilt must be the https URL of the bundle")
            try check(port == nil, "a port is built by the store, not prebuilt")
        }
        try check(closedSource != true || prebuilt != nil, "closedSource is for prebuilt plugins: there is nothing to build from")
        if let verified {
            try check(prebuilt != nil && closedSource != true, "\"verified\" is for prebuilt plugins with public source")
            try check(MarketValidation.isLowerHex(verified.sha256, length: 64), "verified.sha256 must be 64 lowercase hex digits")
            try check(!verified.by.trimmingCharacters(in: .whitespaces).isEmpty && verified.by.count <= 100, "verified.by must name who rebuilt it")
        }
        guard let port else { return }
        try check([GopeedConversion.compat, UserscriptConversion.compat].contains(port.compat), "port.compat must be \"gopeed@2\" or \"userscript@1\"")
        try check(port.homepage.map(MarketValidation.isHTTPS) ?? true, "port.homepage must be an https URL")
        try check((try? AreaPermissions(reviewed: JSONEncoder().encode(port.permissions))) != nil, "port.permissions cannot be read")
        if let build = port.build {
            // Nothing of the author's runs in CI: the bundle is the script plus the pinned files.
            try check(build.command == nil || !isUserscript, "a userscript has no build.command")
            try build.validate(file: file)
        }
        for (url, hash) in port.pins ?? [:] {
            try check(isUserscript, "pins are for userscripts (compat \"userscript@1\")")
            let scheme = URL(string: url)?.scheme?.lowercased()
            try check(scheme == "https" || scheme == "http", "pins keys must be the http(s) URLs written in the script")
            try check(MarketValidation.isLowerHex(hash, length: 64), "pins values must be lowercase sha256 hex")
        }
    }

    // MARK: The index entry

    /// What the index says about the plugin once its bundle is there: read from the bundle, with the
    /// author's signature on it checked.
    public func marketEntry(bundle data: Data, urls: [String], commit release: ReleaseCommit, limits: TarArchive.Limits = .default) throws -> MarketEntry {
        func fail(_ reason: String) -> MarketError { .invalidRegistryEntry(file: "\(id).json", reason: reason) }
        let sha256 = Digest.sha256Hex(data)
        do {
            try release.verify(commit: commit, key: AuthorKey(openSSH: authorKey ?? ""), bundleSHA256: sha256)
        } catch {
            throw fail(error.localizedDescription)
        }
        if let verified, verified.sha256 != sha256 {
            throw fail("\"verified\" is about another file: remove it, or have the new one rebuilt")
        }
        let files = try TarArchive.read(data, limits: limits)
        var entry = try describe(files)
        entry.icon = Self.icon(files).flatMap { MarketIcon.name(for: $0) }
        entry.minimumVersion = minimumVersion
        entry.revocationReason = revocationReason
        entry.release = .init(origin: origin, closedSource: closedSource ?? false, verified: verified.map { .init(by: $0.by) },
                              authorKey: try AuthorKey(openSSH: authorKey ?? "").openSSH, commit: release.raw.base64EncodedString())
        entry.bundle = .init(sha256: sha256, size: Int64(data.count), urls: urls)
        return entry
    }

    /// The picture the app shows for the installed plugin.
    static func icon(_ files: [TarArchive.Entry]) -> Data? {
        func file(_ name: String) -> Data? { files.first { $0.path == name && $0.kind == .file }?.data }
        struct Record: Decodable { var icon: String? }
        for name in ["plugin.json", "manifest.json"] {
            if let icon = file(name).flatMap({ try? JSONDecoder().decode(Record.self, from: $0) })?.icon { return file(icon) }
        }
        return files.first { $0.path.hasSuffix(".user.js") && !$0.path.contains("/") }
            .flatMap { UserscriptMetadata.parse(String(decoding: $0.data, as: UTF8.self)) }
            .flatMap(UserscriptConversion.iconURL).flatMap { file(UserscriptConversion.resourceFile(for: $0)) }
    }

    /// Name, version, permissions and so on, from the plugin's own files.
    private func describe(_ files: [TarArchive.Entry]) throws -> MarketEntry {
        func fail(_ reason: String) -> MarketError { .invalidRegistryEntry(file: "\(id).json", reason: reason) }
        func file(_ name: String) -> Data? { files.first { $0.path == name && $0.kind == .file }?.data }
        guard let data = file("plugin.json") else { throw fail("the bundle has no plugin.json at its top") }
        var manifest: PluginManifest
        struct More: Decodable { var description: String?; var minAppVersion: String? }
        let more: More
        do {
            manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
            more = try JSONDecoder().decode(More.self, from: data)
        } catch {
            throw fail("plugin.json cannot be read: \(error)")
        }
        guard manifest.id == id else { throw fail("plugin.json is for \"\(manifest.id)\"") }
        // Nobody can have tried it with one that is still to come.
        if let range = manifest.apiVersion, range.max > PluginAPI.version {
            throw fail("apiVersion is \(range), and there is none after \(PluginAPI.version) yet")
        }
        do {
            if port == nil, let texts = try PluginTexts.read(files: files.filter { $0.kind == .file }.map { ($0.path, $0.data) }) {
                manifest.locales = (manifest.locales ?? [:]).merging(texts) { _, file in file }
            }
            try manifest.checkLanguages()
        } catch {
            throw fail(error.localizedDescription)
        }
        if let port, port.compat == GopeedConversion.compat {
            guard let data = file("manifest.json"), let theirs = try? JSONDecoder().decode(GopeedManifestSummary.self, from: data) else {
                throw fail("the bundle has no readable manifest.json (a Gopeed extension)")
            }
            guard theirs.version == manifest.version else { throw fail("manifest.json says version \(theirs.version ?? "none"), plugin.json \(manifest.version)") }
            return try listing(name: port.name ?? theirs.title ?? theirs.name, version: manifest.version,
                               summary: port.summary ?? theirs.description, author: port.author ?? theirs.author,
                               homepage: port.homepage ?? theirs.homepage, envs: ["js"], port: port, texts: manifest)
        }
        if let port {
            let script = files.first { $0.path.hasSuffix(".user.js") && !$0.path.contains("/") }
                .flatMap { UserscriptMetadata.parse(String(decoding: $0.data, as: UTF8.self)) }
            // `@name:ja` and the like, unless the store has its own.
            if let script { manifest.addTranslations(of: script, name: port.name == nil, summary: port.summary == nil) }
            return try listing(name: port.name ?? script?.first("name") ?? id, version: manifest.version,
                               summary: port.summary ?? script?.first("description"), author: port.author ?? script?.first("author"),
                               homepage: port.homepage, envs: ["js"], port: port, texts: manifest)
        }
        var entry = try listing(name: manifest.name, version: manifest.version, summary: manifest.summary, author: manifest.author,
                                homepage: manifest.homepage, envs: Array(Set(manifest.requiredEnvs)).sorted(), port: nil, texts: manifest)
        entry.description = more.description
        entry.minAppVersion = more.minAppVersion
        entry.apiVersion = manifest.apiVersion
        entry.compat = manifest.compat
        entry.type = manifest.type == .daemon ? "daemon" : nil
        entry.permissions = try JSONDecoder().decode(MarketJSON.self, from: JSONEncoder().encode(manifest.allPermissions))
        return entry
    }

    private func listing(name: String, version: String, summary: String?, author: String?, homepage: String?, envs: [String],
                         port: Port?, texts: PluginManifest) throws -> MarketEntry {
        guard !name.isEmpty, !version.isEmpty, version != "0", !version.contains(where: \.isWhitespace) else {
            throw MarketError.invalidRegistryEntry(file: "\(id).json", reason: "the plugin needs a name and a version")
        }
        var entry = MarketEntry(id: id, name: name, version: version, summary: summary ?? "", author: author ?? "",
                                homepage: homepage.flatMap { MarketValidation.isHTTPS($0) ? $0 : nil }, envs: envs, compat: port?.compat,
                                minAppVersion: port?.minAppVersion, permissions: port?.permissions ?? .object([:]), source: source, bundle: nil)
        entry.language = texts.language
        entry.defaultLanguage = texts.defaultLanguage
        // A language without a name or summary of its own stays: it says that the plugin has it.
        entry.locales = texts.locales?.mapValues { .init(name: $0.name, summary: $0.summary, description: $0.description) }
        return entry
    }
}
