import Foundation
import Observation
import DMCore
import DMMarket

/// The update sources (`SourceList`: one fixed in the store build, the user's own list in the full build),
/// their indexes, and installing and updating plugins from them. Removing a source delists its plugins
/// (`PluginRegistry.setSources`); turning it off only stops looking at it.
///
/// Revocation (user decision 2026-12-20): a plugin that has been in a market stays in its index for
/// good; the market pulls versions with the entry's `minimumVersion` ("inf" pulls them all). Each
/// verified index is kept on disk and replaced by the next fetch; its minimum versions and reasons
/// go to the plugin registry. A revoked version can't be installed; one already installed keeps
/// running and shows the warning with the reason (user decision 2026-12-21). Opening Manage Plug-ins fetches
/// every index again, the plugins tab when the last time is a few hours ago; installing an install file fetches its market's index first (a failed fetch
/// does not block the install, the cached index is used).
@MainActor
@Observable
final class MarketService {
    private var list: SourceList
    private(set) var indexes: [String: MarketIndex] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var loading = false
    @ObservationIgnored private var refreshing: Task<Void, Never>?

    @ObservationIgnored private let layout: StorageLayout
    @ObservationIgnored private let plugins: PluginRegistry
    @ObservationIgnored private let client: MarketClient
    @ObservationIgnored private let cache: MarketIndexCache

    init(layout: StorageLayout, plugins: PluginRegistry, transport: any HTTPTransport = URLSessionTransport.shared) {
        self.layout = layout
        self.plugins = plugins
        client = MarketClient(transport: transport, stateStore: JSONFileKeyValueStore(fileURL: layout.marketStateFile))
        cache = MarketIndexCache(directory: layout.marketIndexesDir)
        list = SourceList(presets: OfficialSource.presets(for: BuildFlavor.current),
                          file: BuildFlavor.current.canManageSources ? layout.marketSourcesFile : nil)
        plugins.setSources(Set(list.sources.map(\.id)))
        loadCachedIndexes()
    }

    /// Cached indexes of every source ever fetched, removed ones included: when one is added back, the
    /// revocations last seen for its plugins still count.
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

    // MARK: Update sources

    var sources: [UpdateSource] { list.sources }
    var missingPresets: [UpdateSource] { list.missingPresets }
    func isPreset(_ source: UpdateSource) -> Bool { list.presets.contains { $0.id == source.id } }
    func source(of plugin: InstalledPlugin) -> UpdateSource? { list.source(plugin.namespace) }

    /// The user may install plugins without a store's signature, from files.
    var allowsUnsigned: Bool { list.sources.contains { $0.isUnsigned && $0.isEnabled } }

    /// The sources that are looked at: turned on, with a signed index.
    private var active: [MarketSource] { list.sources.filter(\.isEnabled).compactMap(\.market) }

    #if !STORE_BUILD
    /// What is at an address the user pasted; nothing is added yet.
    func find(_ address: SourceAddress) async throws -> [(source: UpdateSource, plugins: Int)] { try await client.sources(at: address) }

    func add(_ source: UpdateSource) async throws {
        do {
            try list.add(source, installed: Set(plugins.plugins.map(\.namespace)))
        } catch SourceList.Failure.alreadyThere(let name) {
            throw UserFacingError(L("This source is already there: \"\(name)\""))
        } catch SourceList.Failure.reservedID(let id) {
            throw UserFacingError(L("This source's ID \"\(id)\" is Indium's own and can't be added"))
        } catch SourceList.Failure.otherKey(let id) {
            throw UserFacingError(L("There was a source with the same ID (\(id)) and another public key, and its plug-ins are still installed. Delete them before adding this one"))
        }
        sourcesChanged()
        if let market = list.source(source.id)?.market { await refresh(market) }
    }

    /// Its plugins stay and keep running, delisted (user decision 2026-12-22). The cached index stays on
    /// disk for when the source is added back.
    func remove(_ source: UpdateSource) {
        list.remove(source.id)
        client.forgetMarket(id: source.id)
        indexes[source.id] = nil
        errors[source.id] = nil
        sourcesChanged()
    }

    func reorder(_ ids: [String]) { list.reorder(ids) }

    func setEnabled(_ source: UpdateSource, _ on: Bool) {
        list.setEnabled(source.id, on)
        errors[source.id] = nil
        if on, let market = source.market { Task { await refresh(market) } }
    }

    private func sourcesChanged() { plugins.setSources(Set(list.sources.map(\.id))) }
    #endif

    // MARK: What there is to install

    typealias Offer = PluginOffer

    /// Every plugin that can be installed, in the order of the user's sources.
    private var offers: [Offer] {
        active.flatMap { source in (indexes[source.id]?.installablePlugins ?? []).map { Offer(entry: $0.localized(for: plugins.languages), source: source) } }
    }

    /// The plugins that are not installed, whatever source they are from. One the user has, from any
    /// source, is not offered again, unless it was delisted.
    var uninstalled: [Offer] {
        Offer.merged(offers, installed: plugins.plugins.filter { !plugins.isDelisted($0.id) }.map { ($0.manifest.id, $0.manifest.name) })
    }

    /// Newer versions of the installed plugins, by plugin id; each only from the source it came from.
    var updates: [String: Offer] {
        Dictionary(uniqueKeysWithValues: offers.filter { offer in
            guard let plugin = plugins.plugin(offer.id), isSupported(offer.entry) else { return false }
            return MarketEntry.compareVersions(offer.entry.version, plugin.manifest.version) == .orderedDescending
        }.map { ($0.id, $0) })
    }

    /// What went wrong with the sources that are looked at, by name.
    var failures: [(name: String, text: String)] { active.compactMap { source in errors[source.id].map { (source.name, $0) } } }

    /// The file with the picture of a plugin that is not installed, kept in the caches: its name says what is in it.
    func icon(_ offer: Offer) async -> URL? {
        guard let name = offer.entry.icon, MarketIcon.isValid(name) else { return nil }
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Market/" + name)
        if !FileManager.default.fileExists(atPath: file.path) {
            guard let data = try? await client.icon(offer.entry, list: offer.source.indexURL) else { return nil }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(whole: file)
        }
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    // MARK: Index

    /// Fetches every index (Manage Plug-ins does this each time it opens).
    /// It goes on when the screen that asked for it is left, and one that asks meanwhile waits for the same.
    func refresh() async {
        if let refreshing { return await refreshing.value }
        loading = true
        let task = Task {
            await withTaskGroup(of: Void.self) { group in
                for source in active { group.addTask { await self.refresh(source) } }
            }
            UserDefaults.standard.set(Date(), forKey: Self.refreshedKey)
            loading = false
            refreshing = nil
        }
        refreshing = task
        await task.value
    }

    private static let refreshedKey = "sourcesRefreshed"

    /// For the plugins tab, which shows how many updates there are: not more often than every few hours.
    func refreshIfOld() async {
        let last = UserDefaults.standard.object(forKey: Self.refreshedKey) as? Date ?? .distantPast
        if abs(last.timeIntervalSinceNow) > 6 * 3600 { await refresh() }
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
        if let source = active.first(where: { $0.id == marketID }) { await refresh(source) }
        return indexes[marketID] ?? cache.load(marketID: marketID)
    }

    /// Where a directory page's install link leads (`AppModel.marketFocus`). Only sources already
    /// added count: a link never adds one or installs by itself.
    enum Focus {
        case unknownMarket(URL)
        case off(MarketSource)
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
        guard let known = sources.first(where: { $0.indexURL.map { same($0, request.list) } ?? false }), let source = known.market
        else { return .unknownMarket(request.list) }
        guard known.isEnabled else { return .off(source) }
        guard let index = indexes[source.id] else {
            if let error = errors[source.id] { return .failed(source, error) }
            return .loading(source)
        }
        guard let entry = index.plugins.first(where: { $0.id == request.pluginID }) else { return .missing(source, request.pluginID) }
        return .found(source, entry.localized(for: plugins.languages))
    }

    /// Whether this build can run the plugin (runtime environments, compat layer, app version, plug-in API).
    func isSupported(_ entry: MarketEntry) -> Bool {
        let compatOK = entry.compat == nil || [GopeedConversion.compat, UserscriptConversion.compat].contains(entry.compat)
        return compatOK && entry.canRun(availableEnvs: BuildFlavor.current.supportedEnvs,
                                        appVersion: BuildFlavor.appVersion, apiVersion: plugins.apiVersion)
    }

    func installed(_ entry: MarketEntry, from source: MarketSource) -> InstalledPlugin? {
        plugins.plugin("\(source.id)/\(entry.id)")
    }

    /// The warning for an installed plugin that was pulled: delisted (also when its update source was
    /// removed), or this version revoked.
    /// It keeps running (user decision 2026-12-21); the market just won't install it again.
    func revocationNote(_ plugin: InstalledPlugin) -> String? {
        guard plugins.isRevoked(plugin.id) else { return nil }
        if plugins.isDelisted(plugin.id) { return L("Delisted") }
        return L("Version revoked")
    }

    /// The warning with the market's reason, e.g. "Pulled: malicious script found".
    func revocationMessage(_ plugin: InstalledPlugin) -> String? {
        guard let note = revocationNote(plugin) else { return nil }
        if plugins.hasNoSource(plugin.id) { return L("\(note): its source has been deleted") }
        var message = note
        if let reason = plugins.revocationReason(plugin.id) { message = L("\(message): \(reason)") }
        if let minimum = plugins.minimumVersions[plugin.id], minimum != PluginVersion.delisted {
            message = L("\(message) (update to \(minimum) or later)")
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
            throw UserFacingError(entry.isDelisted ? L("\"\(entry.name)\" has been delisted") : L("\"\(entry.name)\" \(entry.version) has been revoked"))
        }
        guard let reviewed = try? entry.reviewedPermissions() else {
            throw UserFacingError(L("The permissions of \"\(entry.name)\" in the plug-in list can't be read"))
        }
        let release = try release(of: entry)
        let current = installed(entry, from: source), before = current.flatMap { installedRelease($0.id) }
        if let before { try check(entry, release, replaces: before) }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let folder = try await client.downloadBundle(entry, into: work)
            var manifest = try PluginManifest.load(from: folder).localized(for: plugins.languages)
            guard manifest.id == entry.id else {
                throw UserFacingError(L("The package's ID (\(manifest.id)) doesn't match the one in the plug-in list (\(entry.id))"))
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
        try JSONEncoder().encode(prepared.release).write(whole: releaseFile(plugin.id))
    }

    // MARK: Where a plugin comes from (plan section 15, how a plugin is published)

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
            throw UserFacingError(L("\"\(entry.name)\" has a wrong author signature and wasn't installed: this isn't the file the author released."))
        }
    }

    private func check(_ entry: MarketEntry, _ release: InstalledRelease, replaces before: InstalledRelease) throws {
        do {
            try before.check(update: release)
        } catch InstalledRelease.Refusal.otherAuthor {
            throw UserFacingError(L("\"\(entry.name)\" \(entry.version) isn't signed by the original author, so it wasn't updated. The version you have still works; to switch to this one, delete the plug-in first and install it again."))
        } catch InstalledRelease.Refusal.older(let version) {
            throw UserFacingError(L("A newer \"\(entry.name)\" \(version) is already installed"))
        }
    }

    func discard(_ prepared: Prepared) { try? FileManager.default.removeItem(at: prepared.work) }
}

/// The sources a new installation has: two signed lists on the same site (indium-app.github.io), each
/// with its own signing key. `se.json` is what the App Store build offers; `extra.json` holds plugins
/// only the full build can offer. The private keys are secrets of the `signing` environment in
/// indium-app/indium-app-website. The names show only where the user manages sources (the full build).
enum OfficialSource {
    static let store = UpdateSource(
        id: "official",
        name: L("Indium Plug-in List (SE)"),
        indexURL: URL(string: "https://indium-app.github.io/se.json")!,
        publicKey: "96M0DV73VoCd3lxAZ/89P6w43pGkzJzRD1CeE4mTS5I=")

    static let extra = UpdateSource(
        id: "official-extra",
        name: L("Indium Plug-in Store (Extra)"),
        indexURL: URL(string: "https://indium-app.github.io/extra.json")!,
        publicKey: "e14R3WKHXcsIDSIf9b8bzPn8JTOnOsnpPu7sRWg0/hA=")

    /// Plugin folders and userscripts the user installs from files; nobody signed or reviewed them.
    static let unsigned = UpdateSource(id: "local", name: L("Unsigned Plug-ins"), indexURL: nil, publicKey: nil)

    /// Where to say that a plug-in of these lists does what it should not (the App Store wants that, guideline 4.7.1); nil: it is none of theirs.
    static func reports(on plugin: InstalledPlugin) -> URL? {
        [store.id, extra.id].contains(plugin.namespace) ? URL(string: "https://github.com/indium-app/indium-app-website/issues") : nil
    }

    static func presets(for flavor: BuildFlavor) -> [UpdateSource] {
        switch flavor {
        case .store: return [store]
        case .full: return [store, extra, unsigned]
        }
    }
}
