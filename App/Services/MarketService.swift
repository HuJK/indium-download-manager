import Foundation
import Observation
import DMCore
import DMMarket

/// Market list (fixed in the store build, user-managed in the full build), indexes and installs.
///
/// Revocation (user decision 2026-12-20): a plugin that has been in a market stays in its index for
/// good; the market pulls versions with the entry's `minimumVersion` ("inf" pulls them all). Each
/// verified index is kept on disk and replaced by the next fetch; its minimum versions and reasons
/// go to the plugin registry. A revoked version can't be installed; one already installed keeps
/// running and shows the warning with the reason (user decision 2026-12-21). Opening the market screen fetches
/// every index again; installing an install file fetches its market's index first (a failed fetch
/// does not block the install, the cached index is used).
@MainActor
@Observable
final class MarketService {
    private(set) var sources: [MarketSource] = []
    private(set) var indexes: [String: MarketIndex] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var loading = false

    @ObservationIgnored private let layout: StorageLayout
    @ObservationIgnored private let plugins: PluginRegistry
    @ObservationIgnored private let client: MarketClient
    @ObservationIgnored private let cache: MarketIndexCache

    init(layout: StorageLayout, plugins: PluginRegistry) {
        self.layout = layout
        self.plugins = plugins
        client = MarketClient(stateStore: JSONFileKeyValueStore(fileURL: layout.marketStateFile))
        cache = MarketIndexCache(directory: layout.marketIndexesDir)
        loadSources()
        loadCachedIndexes()
    }

    /// Cached indexes of every market ever fetched, removed ones included: a plugin from a market
    /// the user removed keeps the revocations last seen for it.
    private func loadCachedIndexes() {
        let ids = Set(sources.map(\.id))
        for index in cache.loadAll() {
            if ids.contains(index.market.id) { indexes[index.market.id] = index }
            plugins.setMinimumVersions(index.minimumVersions, reasons: index.revocationReasons, market: index.market.id)
            holdInstalled(to: index, market: index.market.id)
        }
    }

    /// Plugins already installed are held to what the index says of their version now. It may take
    /// permissions away; more than before needs the user (an update).
    private func holdInstalled(to index: MarketIndex, market: String) {
        var reviewed: [String: AreaPermissions] = [:]
        for entry in index.plugins where plugins.plugin("\(market)/\(entry.id)")?.manifest.version == entry.version {
            reviewed[entry.id] = try? entry.reviewedPermissions()
        }
        if !reviewed.isEmpty { plugins.setReviewed(reviewed, market: market) }
    }

    private func accept(_ index: MarketIndex, from source: MarketSource) {
        indexes[source.id] = index
        errors[source.id] = nil
        try? cache.save(index)
        plugins.setMinimumVersions(index.minimumVersions, reasons: index.revocationReasons, market: source.id)
        holdInstalled(to: index, market: source.id)
    }

    // MARK: Market list

    private func loadSources() {
        var list = OfficialMarket.sources(for: BuildFlavor.current)
        if BuildFlavor.current.canManageMarkets,
           let data = try? Data(contentsOf: layout.marketSourcesFile),
           let saved = try? JSONDecoder().decode([MarketSource].self, from: data) {
            list += saved.filter { !$0.builtin }
        }
        sources = list
    }

    private func saveSources() {
        let custom = sources.filter { !$0.builtin }
        try? FileManager.default.createDirectory(at: layout.supportRoot, withIntermediateDirectories: true)
        try? JSONEncoder().encode(custom).write(to: layout.marketSourcesFile, options: .atomic)
    }

    #if !STORE_BUILD
    /// Fetches and verifies a market's index with the key the user entered, before adding it.
    func preview(_ source: MarketSource) async throws -> MarketIndex {
        let index = try await client.previewIndex(indexURL: source.indexURL, publicKey: source.publicKey)
        guard index.market.id == source.id else {
            throw UserFacingError("索引裡的目錄 ID 是「\(index.market.id)」，和輸入的「\(source.id)」不一致")
        }
        return index
    }

    /// Full build only: the store build has no way to add a market at all.
    func addSource(_ source: MarketSource) throws {
        guard !sources.contains(where: { $0.id == source.id }) else {
            throw UserFacingError("已經有 ID 為「\(source.id)」的插件目錄")
        }
        sources.append(source)
        saveSources()
    }

    /// Installed plugins from a removed market stay, but no longer get updates. The cached index
    /// stays on disk so their revocations still apply.
    func removeSource(_ id: String) {
        sources.removeAll { $0.id == id && !$0.builtin }
        client.forgetMarket(id: id)
        indexes[id] = nil
        errors[id] = nil
        saveSources()
    }
    #endif

    // MARK: Index

    /// Fetches every market's index (the market screen does this each time it opens).
    func refresh() async {
        loading = true
        defer { loading = false }
        for source in sources { await refresh(source) }
    }

    /// Fetches one market's index. On failure the cached one stays in use. Returns whether it worked.
    @discardableResult
    func refresh(_ source: MarketSource) async -> Bool {
        do {
            accept(try await client.fetchIndex(source), from: source)
            return true
        } catch {
            errors[source.id] = error.marketText
            return false
        }
    }

    /// For an install file: fetch its market's index first; a failure only means the cached index
    /// (or none) decides. Returns the index to check the file against.
    func latestIndex(marketID: String) async -> MarketIndex? {
        if let source = sources.first(where: { $0.id == marketID }) { await refresh(source) }
        return indexes[marketID] ?? cache.load(marketID: marketID)
    }

    /// Whether this build can run the plugin (runtime environments, compat layer, app version).
    /// Where a market page's install link leads (`AppModel.marketFocus`). Only markets already
    /// added count: a link never adds a market or installs by itself.
    enum Focus {
        case unknownMarket(URL)
        case loading(MarketSource)
        case failed(MarketSource, String)
        case missing(MarketSource, String)
        case found(MarketSource, MarketEntry)
    }

    func focus(_ request: MarketFocus?) -> Focus? {
        guard let request else { return nil }
        func same(_ a: URL, _ b: URL) -> Bool {
            a.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
                == b.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        }
        guard let source = sources.first(where: { same($0.indexURL, request.list) }) else { return .unknownMarket(request.list) }
        guard let index = indexes[source.id] else {
            if let error = errors[source.id] { return .failed(source, error) }
            return .loading(source)
        }
        guard let entry = index.plugins.first(where: { $0.id == request.pluginID }) else { return .missing(source, request.pluginID) }
        return .found(source, entry)
    }

    func isSupported(_ entry: MarketEntry) -> Bool {
        let compatOK = entry.compat == nil || [GopeedConversion.compat, UserscriptConversion.compat].contains(entry.compat)
        return compatOK && entry.canRun(availableEnvs: BuildFlavor.current.supportedEnvs,
                                        appVersion: BuildFlavor.appVersion)
    }

    func installed(_ entry: MarketEntry, from source: MarketSource) -> InstalledPlugin? {
        plugins.plugin("\(source.id)/\(entry.id)")
    }

    /// The warning for an installed plugin its market pulled: delisted, or this version revoked.
    /// It keeps running (user decision 2026-12-21); the market just won't install it again.
    func revocationNote(_ plugin: InstalledPlugin) -> String? {
        guard plugins.isRevoked(plugin.id) else { return nil }
        if plugins.minimumVersions[plugin.id] == PluginVersion.delisted { return "已下架" }
        return "版本已撤銷"
    }

    /// The warning with the market's reason, e.g. "已下架：發現惡意腳本".
    func revocationMessage(_ plugin: InstalledPlugin) -> String? {
        guard let note = revocationNote(plugin) else { return nil }
        var message = note
        if let reason = plugins.revocationReason(plugin.id) { message += "：\(reason)" }
        if let minimum = plugins.minimumVersions[plugin.id], minimum != PluginVersion.delisted {
            message += "（請更新到 \(minimum) 以上）"
        }
        return message
    }

    /// A plugin that was downloaded and verified and waits for the user's word.
    struct Prepared: Identifiable {
        let id = UUID()
        let entry: MarketEntry
        let source: MarketSource
        /// Held to the reviewed permissions: what it will be able to do.
        let manifest: PluginManifest
        /// What this version may do that the installed one may not; nil: not installed yet.
        let additions: [String]?
        /// Where the new version comes from, with its author's signature checked.
        let release: InstalledRelease
        /// The installed version was built from its source and this one was not (or is closed source).
        let isWeaker: Bool
        fileprivate let reviewed: AreaPermissions
        fileprivate let folder: URL
        fileprivate let work: URL

        /// An update that asks for nothing new replaces the old version without a question.
        var needsAnswer: Bool { isWeaker || (additions.map { !$0.isEmpty } ?? true) }
    }

    /// Downloads and verifies (signed index + sha256). Nothing is installed yet: `finish` or `discard`.
    func prepare(_ entry: MarketEntry, from source: MarketSource) async throws -> Prepared {
        guard entry.isInstallable else {
            throw UserFacingError(entry.isDelisted ? "插件目錄已下架「\(entry.name)」" : "插件目錄已撤銷「\(entry.name)」\(entry.version)")
        }
        guard let reviewed = try? entry.reviewedPermissions() else {
            throw UserFacingError("看不懂插件目錄裡「\(entry.name)」的權限")
        }
        let release = try release(of: entry)
        let current = installed(entry, from: source), before = current.flatMap { installedRelease($0.id) }
        if let before { try check(entry, release, replaces: before) }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let folder = try await client.downloadBundle(entry, into: work)
            var manifest = try PluginManifest.load(from: folder)
            guard manifest.id == entry.id else {
                throw UserFacingError("插件包的 ID（\(manifest.id)）和插件目錄的索引（\(entry.id)）不一致")
            }
            manifest.limit(to: reviewed)
            return Prepared(entry: entry, source: source, manifest: manifest,
                            additions: current.map { Self.additions(from: $0, to: manifest) },
                            release: release, isWeaker: before?.isWeakened(by: release) ?? false, reviewed: reviewed, folder: folder, work: work)
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw error
        }
    }

    private static func additions(from old: InstalledPlugin, to new: PluginManifest) -> [String] {
        if new.isUserscriptCompat { return UserscriptSideload.changes(from: old.manifest, to: new) }
        var before = old.manifest.allPermissions
        // The user's own choice about sign-ins is not what the plugin asked for.
        if let declared = old.declaredCookies { before.cookies = declared }
        return new.allPermissions.beyond(before)
    }

    /// The user agreed (or did not have to): into the market's namespace, held to the review.
    func finish(_ prepared: Prepared) throws {
        defer { discard(prepared) }
        let plugin = try plugins.install(from: prepared.folder, namespace: prepared.source.id, reviewed: prepared.reviewed)
        try JSONEncoder().encode(prepared.release).write(to: releaseFile(plugin.id), options: .atomic)
    }

    // MARK: Where a plugin comes from (plan section 15, 插件怎麼上架)

    private func releaseFile(_ pluginID: String) -> URL { plugins.stateFile("release.json", for: pluginID) }

    /// What was remembered when the plugin was installed from a market; nil for others.
    func installedRelease(_ pluginID: String) -> InstalledRelease? {
        (try? Data(contentsOf: releaseFile(pluginID))).flatMap { try? JSONDecoder().decode(InstalledRelease.self, from: $0) }
    }

    /// The author's signature is on the very file the market offers.
    private func release(of entry: MarketEntry) throws -> InstalledRelease {
        do {
            return try InstalledRelease(entry)
        } catch {
            throw UserFacingError("「\(entry.name)」的作者簽章不對，沒有安裝：這個檔案不是作者發的那一個。")
        }
    }

    private func check(_ entry: MarketEntry, _ release: InstalledRelease, replaces before: InstalledRelease) throws {
        do {
            try before.check(update: release)
        } catch InstalledRelease.Refusal.otherAuthor {
            throw UserFacingError("「\(entry.name)」\(entry.version) 不是原本的作者簽的，沒有更新。現在的版本照常可以用；要換成這一個，先刪除插件再安裝。")
        } catch InstalledRelease.Refusal.older(let version) {
            throw UserFacingError("已經安裝比較新的「\(entry.name)」\(version)")
        }
    }

    func discard(_ prepared: Prepared) { try? FileManager.default.removeItem(at: prepared.work) }
}

/// The built-in markets: two signed lists on the same site (indium-app.github.io; the organization
/// was indium-plugins until 2026-12-22), each with its own signing key. To the app they are two
/// separate markets. `store.json` is what the App Store build offers; `full.json` holds plugins that
/// would be hard to get through App Store review, and only the full build shows it. The private keys
/// are secrets of the `signing` environment in indium-app/indium-app-website.
enum OfficialMarket {
    static let store = MarketSource(
        id: "official",
        name: "官方插件目錄",
        indexURL: URL(string: "https://indium-app.github.io/store.json")!,
        publicKey: "96M0DV73VoCd3lxAZ/89P6w43pGkzJzRD1CeE4mTS5I=",
        builtin: true)

    static let full = MarketSource(
        id: "official-full",
        name: "官方插件目錄（完整版）",
        indexURL: URL(string: "https://indium-app.github.io/full.json")!,
        publicKey: "e14R3WKHXcsIDSIf9b8bzPn8JTOnOsnpPu7sRWg0/hA=",
        builtin: true)

    static func sources(for flavor: BuildFlavor) -> [MarketSource] {
        switch flavor {
        case .store: return [store]
        case .full: return [store, full]
        }
    }
}
