import Foundation

/// One line of the user's list of update sources (user decision 2026-12-22): where plugins are installed
/// and updated from. All of them are equal: each can be turned off, removed and added again.
///
/// A plugin belongs to the source it came from (`id` is its namespace). Removing the source delists its
/// plugins: they keep running, but nothing installs or updates them any more.
public struct UpdateSource: Codable, Hashable, Identifiable, Sendable {
    /// Equals `market.id` in the index; also the namespace of the plugins that came from it.
    public var id: String
    public var name: String
    /// The signed index and the Ed25519 key that must have signed it; nil: plugins without a store's
    /// signature, which the user installs from files.
    public var indexURL: URL?
    public var publicKey: String?
    public var isEnabled: Bool

    public init(id: String, name: String, indexURL: URL?, publicKey: String?, isEnabled: Bool = true) {
        self.id = id
        self.name = name
        self.indexURL = indexURL
        self.publicKey = publicKey
        self.isEnabled = isEnabled
    }

    public init(_ market: MarketSource) {
        self.init(id: market.id, name: market.name, indexURL: market.indexURL, publicKey: market.publicKey)
    }

    /// What `MarketClient` fetches; nil for the source of unsigned plugins.
    public var market: MarketSource? {
        guard let indexURL, let publicKey else { return nil }
        return MarketSource(id: id, name: name, indexURL: indexURL, publicKey: publicKey)
    }

    /// Plugins the user installs from files.
    public var isUnsigned: Bool { market == nil }
}

/// The list itself. It starts with the presets; what the user changed is kept in one file.
public struct SourceList: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case alreadyThere(name: String)
        /// The id is one the app uses itself.
        case reservedID(String)
        /// Plugins from a removed source with this id and another key are still installed.
        case otherKey(id: String)
    }

    private struct File: Codable {
        var sources: [UpdateSource]
        var formerKeys: [String: String]
    }

    /// What a new installation has, and what can always be added back.
    public let presets: [UpdateSource]
    /// The list cannot be changed (the App Store build).
    public let isFixed: Bool
    public private(set) var sources: [UpdateSource]
    /// The keys of sources that were removed, by id.
    private var formerKeys: [String: String] = [:]
    private let file: URL?

    /// - Parameter file: where changes are kept; nil for a list that is always the presets.
    public init(presets: [UpdateSource], file: URL?) {
        self.presets = presets
        self.file = file
        isFixed = file == nil
        sources = presets
        if let file, let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(File.self, from: data) {
            // A preset's address and key are the app's: a new version may bring new ones.
            sources = saved.sources.map { source in
                guard var preset = presets.first(where: { $0.id == source.id }) else { return source }
                preset.isEnabled = source.isEnabled
                return preset
            }
            formerKeys = saved.formerKeys
        }
    }

    private func save() {
        guard let file else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(File(sources: sources, formerKeys: formerKeys)).write(to: file, options: .atomic)
    }

    public func source(_ id: String) -> UpdateSource? { sources.first { $0.id == id } }

    /// Presets the user removed.
    public var missingPresets: [UpdateSource] { presets.filter { source($0.id) == nil } }

    /// - Parameter installed: the namespaces that have plugins installed.
    public mutating func add(_ source: UpdateSource, installed: Set<String>) throws {
        guard !isFixed else { return }
        if let there = self.source(source.id) { throw Failure.alreadyThere(name: there.name) }
        var source = source
        if let preset = presets.first(where: { $0.id == source.id }) {
            guard preset.publicKey == source.publicKey else { throw Failure.reservedID(source.id) }
            source = preset
        } else if ["builtin", "local"].contains(source.id) {
            throw Failure.reservedID(source.id)
        } else if installed.contains(source.id), let former = formerKeys[source.id], former != source.publicKey {
            throw Failure.otherKey(id: source.id)
        }
        source.isEnabled = true
        formerKeys[source.id] = nil
        sources.append(source)
        save()
    }

    public mutating func remove(_ id: String) {
        guard !isFixed, let source = source(id) else { return }
        formerKeys[id] = source.publicKey
        sources.removeAll { $0.id == id }
        save()
    }

    /// The order counts: of two plugins with the same name, the one from the earlier source is offered.
    public mutating func reorder(_ ids: [String]) {
        guard !isFixed, ids.count == sources.count, Set(ids) == Set(sources.map(\.id)) else { return }
        sources = ids.compactMap(source)
        save()
    }

    public mutating func setEnabled(_ id: String, _ on: Bool) {
        guard !isFixed, let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].isEnabled = on
        save()
    }
}

/// A plugin one of the sources has.
public struct PluginOffer: Identifiable, Sendable {
    public let entry: MarketEntry
    public let source: MarketSource
    /// The plugin's full id, once installed.
    public var id: String { "\(source.id)/\(entry.id)" }

    public init(entry: MarketEntry, source: MarketSource) {
        self.entry = entry
        self.source = source
    }

    /// All sources as one list, by name (user decision 2026-12-22). Offers come in the order of the
    /// user's sources; one with the name or id of an earlier one, or of an installed plugin, is left out.
    public static func merged(_ offers: [PluginOffer], installed: [(id: String, name: String)] = []) -> [PluginOffer] {
        func key(_ name: String) -> String {
            name.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
        }
        var ids = Set(installed.map(\.id)), names = Set(installed.map { key($0.name) })
        return offers.filter { offer in
            guard !ids.contains(offer.entry.id), !names.contains(key(offer.entry.name)) else { return false }
            ids.insert(offer.entry.id)
            names.insert(key(offer.entry.name))
            return true
        }.sorted { $0.entry.name.localizedStandardCompare($1.entry.name) == .orderedAscending }
    }
}

/// The one line a user pastes to add a source: the address of a signed list, or of a directory's web
/// page. The key that must have signed the list may come with it (`#key=<base64>`); else it is taken from
/// the site's `lists.json`, and the user compares the fingerprint.
public struct SourceAddress: Hashable, Sendable {
    public var url: URL
    public var publicKey: String?

    public init?(_ text: String) {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // indium://source?url=..., what a directory's page links to.
        if let link = URLComponents(string: text), link.scheme?.lowercased() == "indium", link.host == "source",
           let inner = link.queryItems?.first(where: { $0.name == "url" })?.value {
            text = inner
        }
        if !text.contains("://") { text = "https://" + text }
        let parts = text.split(separator: "#", maxSplits: 1).map(String.init)
        guard let first = parts.first, let url = URL(string: first), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.contains(".") == true || url.host == "localhost" else { return nil }
        self.url = url
        if parts.count > 1, parts[1].hasPrefix("key=") {
            let key = String(parts[1].dropFirst(4)).removingPercentEncoding ?? ""
            guard MarketSource.fingerprint(ofPublicKey: key) != nil else { return nil }
            publicKey = key
        }
    }

    /// The address as people write it, without the app's link around it.
    public var text: String { url.absoluteString + (publicKey.map { "#key=" + $0 } ?? "") }

    /// The address is a list's own, not a page's.
    public var isList: Bool { url.path.lowercased().hasSuffix(".json") }

    /// The site's list of lists: next to the list, or in the page's folder.
    public var listsURL: URL {
        var folder = url.absoluteString.components(separatedBy: "?")[0]
        if isList || !folder.hasSuffix("/") {
            let last = url.lastPathComponent
            folder = isList || last.contains(".") ? String(folder.dropLast(last.count)) : folder + "/"
        }
        return URL(string: folder + "lists.json") ?? url
    }

    /// The part of `lists.json` that counts.
    struct Site: Decodable {
        struct List: Decodable {
            var file: String
            var publicKey: String
        }
        var lists: [List]
    }
}

extension MarketClient {
    /// The sources at an address, each list fetched and its signature checked. Throws `keyNeeded` when the
    /// address is a list and nothing says which key signs it.
    public func sources(at address: SourceAddress) async throws -> [(source: UpdateSource, plugins: Int)] {
        func look(_ url: URL, _ key: String) async throws -> (source: UpdateSource, plugins: Int) {
            let index = try await previewIndex(indexURL: url, publicKey: key)
            return (UpdateSource(id: index.market.id, name: index.market.name, indexURL: url, publicKey: key), index.installablePlugins.count)
        }
        if address.isList, let key = address.publicKey { return [try await look(address.url, key)] }
        let site: SourceAddress.Site
        do {
            site = try JSONDecoder().decode(SourceAddress.Site.self, from: try await fetchFile(address.listsURL, limit: 1 << 20))
        } catch {
            if address.isList { throw SourceAddressError.keyNeeded }
            throw error is DecodingError ? SourceAddressError.notADirectory : error
        }
        let lists = site.lists.compactMap { list in URL(string: list.file, relativeTo: address.listsURL).map { ($0.absoluteURL, list.publicKey) } }
            .filter { !address.isList || $0.0 == address.url }
        guard !lists.isEmpty else { throw address.isList ? SourceAddressError.keyNeeded : SourceAddressError.notADirectory }
        var found: [(source: UpdateSource, plugins: Int)] = []
        for (url, key) in lists { found.append(try await look(url, key)) }
        return found
    }
}

public enum SourceAddressError: Error, Equatable, Sendable {
    /// The list's public key has to be given.
    case keyNeeded
    /// Nothing at the address says it is a plug-in directory.
    case notADirectory
}
