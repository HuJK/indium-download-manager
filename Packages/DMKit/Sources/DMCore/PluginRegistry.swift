import Foundation
import Observation

/// An installed plugin. `id` is namespaced: "builtin/<id>", "<marketID>/<id>" or "local/<id>".
public struct InstalledPlugin: Identifiable, Hashable, Sendable {
    public var id: String
    public var namespace: String
    public var manifest: PluginManifest
    public var directory: URL
    public var builtin: Bool
    /// What the manifest declared for `permissions.cookies` when the user changed it in the settings
    /// (`cookiesAdjustable`); nil: `manifest` has the declared mode.
    public var declaredCookies: CookieAccess? = nil

    /// Whether the app keeps the plugin's login out of its code and pages (plan section 9, custody):
    /// `cookies` is `none` or `managed`.
    public var cookieCustody: Bool { manifest.permissions.cookies != .read }
    /// The plugin lets the user choose custody in its settings. With sockets of its own there is nothing to choose.
    public var cookieCustodyAdjustable: Bool {
        manifest.allPermissions.sockets.isEmpty && [manifest.operation, manifest.engine, manifest.runtime].contains { $0?.permissions.cookiesAdjustable == true }
    }

    /// When it was first installed; an update does not change it.
    public var installedAt = Date.distantPast

    /// What the user reads, best first (BCP 47); `manifest.textLanguage` is what the plugin's texts are in.
    public var languages: [String] = Locale.preferredLanguages

    /// The user's own rules for this plugin (its settings page), asked before what it declared.
    public var userFirewall = FirewallRules()
    /// The plugin's firewall, one for all its areas: the user's rules, then what the manifest declares, and
    /// nothing else goes through.
    public var firewall: FirewallRules { declaredFirewall.after(userFirewall) }
    /// A built-in engine's settings have no code of their own that would declare anything: its tasks say where to.
    public var declaredFirewall: FirewallRules {
        manifest.operation == nil && manifest.engine == nil && manifest.runtime == nil ? FirewallRules() : manifest.allPermissions.rules
    }
    public var networkPolicy: NetworkPolicy { NetworkPolicy(layers: [firewall]) }
    /// For what its web pages load by themselves: the user's rules only. Pages bring pictures and scripts from
    /// anywhere; which sites open at all is `web.navigate`'s to say.
    public var pagePolicy: NetworkPolicy { NetworkPolicy(layers: userFirewall.isEmpty ? [] : [userFirewall]) }
    /// The engine this plugin provides, if it has an engine area or is a daemon. Its id is the plugin id.
    public var engineRef: EngineRef? {
        guard manifest.engine != nil || (manifest.type == .daemon && manifest.runtime != nil) else { return nil }
        return EngineRef(id: id, displayName: manifest.name, backgroundCapable: false)
    }
}

/// Where `secret` field values go: the Keychain on Apple platforms. Without one they are kept with
/// the other settings.
public protocol SecretStore: AnyObject, Sendable {
    func secret(_ key: String) -> String?
    func setSecret(_ key: String, _ value: String?)
}

public enum PluginRegistryError: Error, LocalizedError {
    case invalidID(String)
    case builtinCannotBeRemoved
    case notFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidID(let id): return L("Bad plug-in ID: \(id)")
        case .builtinCannotBeRemoved: return L("Built-in plug-ins can't be deleted")
        case .notFound(let id): return L("Plug-in not found: \(id)")
        }
    }
}

/// Installed plugins on disk plus their per-plugin state (settings, storage, WebView data store id).
@MainActor
@Observable
public final class PluginRegistry {
    public private(set) var plugins: [InstalledPlugin] = []
    @ObservationIgnored private let layout: StorageLayout
    @ObservationIgnored private let builtinDirectory: URL?
    @ObservationIgnored private var storages: [String: JSONFileKeyValueStore] = [:]
    @ObservationIgnored public var secrets: SecretStore?
    /// Called after the installed or enabled plugins changed (install, uninstall, reload, on/off).
    @ObservationIgnored public var onChange: (() -> Void)?
    /// Called after the user changed one of a plugin's settings (its id), e.g. so the engine
    /// behind a built-in plugin picks the new values up.
    @ObservationIgnored public var onSettingChange: ((String, SettingsChange) -> Void)?
    /// Called after the user changed a plugin's firewall (its id).
    @ObservationIgnored public var onFirewallChange: ((String) -> Void)?
    @ObservationIgnored private var policies: [String: LivePolicy] = [:]
    /// Built-in plugins this build leaves out (their manifest ids).
    @ObservationIgnored private let excludedBuiltins: Set<String>
    /// Plugins the user turned off: they resolve nothing and their engines take no new tasks.
    public private(set) var disabled: Set<String> = []
    /// The lowest version each market still allows, by full plugin id ("<market>/<id>"), from the
    /// market's last index. An installed version below it is revoked: the market won't install it
    /// again, but the copy already installed keeps running; the app only warns (user decision
    /// 2026-12-21, like the App Store). `PluginVersion.delisted` ("inf") revokes every version.
    public private(set) var minimumVersions: [String: String] = [:]
    /// Why the market revoked or delisted a plugin (`revocationReason` in its index), by full id.
    public private(set) var revocationReasons: [String: String] = [:]
    /// The namespaces of the user's update sources (nil: not checked). A plugin whose source was removed
    /// is delisted: it keeps running, but nothing installs or updates it (user decision 2026-12-22).
    public private(set) var sources: Set<String>?
    /// Recent log lines per plugin (`gopeed.logger`, engine errors), newest last.
    public private(set) var logs: [String: [String]] = [:]
    public static let logLimit = 300

    /// What the user reads, best first. iOS starts the app again when it changes.
    @ObservationIgnored public let languages: [String]

    /// Plugins that come with the app and are ordinary plugins of an update source all the same.
    public struct Preinstalled: Sendable {
        /// Holds a folder for each plugin.
        public var directory: URL
        /// The update source they are from.
        public var namespace: String

        public init(directory: URL, namespace: String) {
            self.directory = directory
            self.namespace = namespace
        }
    }

    public init(layout: StorageLayout, builtinDirectory: URL?, preinstalled: Preinstalled? = nil, secrets: SecretStore? = nil,
                excludedBuiltins: Set<String> = [], languages: [String] = Locale.preferredLanguages) {
        self.languages = languages
        self.layout = layout
        self.builtinDirectory = builtinDirectory
        self.excludedBuiltins = excludedBuiltins
        self.secrets = secrets
        reload()
        if let preinstalled { install(preinstalled) }
    }

    /// Copies them in the first time the app has them. From then on they are like any other plugin (user decision
    /// 2026-12-25): turned off, updated from their source, or removed, and one the user removed stays away. A new version of
    /// the app brings its newer ones with it.
    private func install(_ preinstalled: Preinstalled) {
        let record = layout.pluginStateDir.appendingPathComponent("preinstalled.json")
        let before = Set((try? JSONDecoder().decode([String].self, from: Data(contentsOf: record))) ?? [])
        var brought = before
        let folders = (try? FileManager.default.contentsOfDirectory(at: preinstalled.directory, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            guard let manifest = try? PluginManifest.load(from: folder) else { continue }
            let id = "\(preinstalled.namespace)/\(manifest.id)"
            if let there = plugin(id) {
                brought.insert(id)
                guard PluginVersion.isBelow(there.manifest.version, minimum: manifest.version) else { continue }
            } else if brought.contains(id) { continue }
            do {
                try install(from: folder, namespace: preinstalled.namespace)
                brought.insert(id)
            } catch { NSLog("[plugins] \(id) cannot be installed: \(error)") }
        }
        guard brought != before else { return }
        try? FileManager.default.createDirectory(at: layout.pluginStateDir, withIntermediateDirectories: true)
        try? JSONEncoder().encode(brought.sorted()).write(to: record, options: .atomic)
    }

    public func plugin(_ id: String) -> InstalledPlugin? { plugins.first { $0.id == id } }

    public func reload() {
        var found: [InstalledPlugin] = []
        if let builtinDirectory {
            found += scan(builtinDirectory, namespace: "builtin", builtin: true)
                .filter { !excludedBuiltins.contains($0.manifest.id) }
        }
        let fm = FileManager.default
        if let namespaces = try? fm.contentsOfDirectory(at: layout.pluginsDir, includingPropertiesForKeys: nil) {
            for ns in namespaces.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                found += scan(ns, namespace: ns.lastPathComponent, builtin: false)
            }
        }
        plugins = found
        for (id, live) in policies { live.current = plugin(id)?.networkPolicy ?? .denyAll }
        disabled = Set(found.map(\.id).filter { FileManager.default.fileExists(atPath: stateDir($0).appendingPathComponent("disabled").path) })
        onChange?()
    }

    /// Installed and turned on: the plugins that may run. Revoked ones included (they only warn).
    public var enabledPlugins: [InstalledPlugin] { plugins.filter { isActive($0.id) } }

    /// The user's on/off switch.
    public func isEnabled(_ id: String) -> Bool { !disabled.contains(id) }

    /// May run: turned on. A market's revocation doesn't stop a plugin that is already installed.
    public func isActive(_ id: String) -> Bool { isEnabled(id) }

    /// True when the installed version is below its market's minimum version, or its update source was
    /// removed. Built-in plugins are never revoked.
    public func isRevoked(_ id: String) -> Bool {
        guard let plugin = plugin(id), !plugin.builtin else { return false }
        return hasNoSource(id) || PluginVersion.isBelow(plugin.manifest.version, minimum: minimumVersions[id])
    }

    /// The update source the plugin came from is not in the user's list any more.
    public func hasNoSource(_ id: String) -> Bool {
        guard let sources, let plugin = plugin(id), !plugin.builtin else { return false }
        return !sources.contains(plugin.namespace)
    }

    /// Every version of it was pulled: by its market, or with its source.
    public func isDelisted(_ id: String) -> Bool {
        hasNoSource(id) || (isRevoked(id) && minimumVersions[id] == PluginVersion.delisted)
    }

    public func setSources(_ namespaces: Set<String>) {
        if sources != namespaces { sources = namespaces }
    }

    /// The market's reason, when the installed version is revoked and the market gave one.
    public func revocationReason(_ id: String) -> String? { isRevoked(id) && !hasNoSource(id) ? revocationReasons[id] : nil }

    /// Replaces one market's minimum versions and their reasons (keys are plugin ids local to the
    /// market). Nothing stops running: revocation only blocks installing and shows a warning.
    public func setMinimumVersions(_ versions: [String: String], reasons: [String: String] = [:],
                                   market namespace: String) {
        let prefix = namespace + "/"
        var updated = minimumVersions.filter { !$0.key.hasPrefix(prefix) }
        for (id, version) in versions { updated[prefix + id] = version }
        var updatedReasons = revocationReasons.filter { !$0.key.hasPrefix(prefix) }
        for (id, reason) in reasons where versions[id] != nil { updatedReasons[prefix + id] = reason }
        if updated != minimumVersions { minimumVersions = updated }
        if updatedReasons != revocationReasons { revocationReasons = updatedReasons }
    }

    public func setEnabled(_ id: String, _ on: Bool) {
        let marker = stateDir(id).appendingPathComponent("disabled")
        if on {
            try? FileManager.default.removeItem(at: marker)
            disabled.remove(id)
        } else {
            try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: marker.path, contents: Data())
            disabled.insert(id)
        }
        onChange?()
    }

    // MARK: Logs

    public func log(_ id: String, _ line: String) {
        let stamp = Self.logTime.string(from: Date())
        var lines = logs[id] ?? readLog(id)
        lines.append("\(stamp) \(line)")
        if lines.count > Self.logLimit { lines.removeFirst(lines.count - Self.logLimit) }
        logs[id] = lines
        let file = stateDir(id).appendingPathComponent("log.txt")
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    public func logLines(_ id: String) -> [String] { logs[id] ?? readLog(id) }

    public func clearLog(_ id: String) {
        logs[id] = []
        try? FileManager.default.removeItem(at: stateDir(id).appendingPathComponent("log.txt"))
    }

    private func readLog(_ id: String) -> [String] {
        guard let text = try? String(contentsOf: stateDir(id).appendingPathComponent("log.txt"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    private static let logTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private func scan(_ dir: URL, namespace: String, builtin: Bool) -> [InstalledPlugin] {
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return items.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { item in
            guard var manifest = loadManifest(item, id: { "\(namespace)/\($0)" }) else { return nil }
            if !builtin, let reviewed = reviewed("\(namespace)/\(manifest.id)") { manifest.limit(to: reviewed) }
            var plugin = InstalledPlugin(id: "\(namespace)/\(manifest.id)", namespace: namespace,
                                         manifest: manifest.localized(for: languages), directory: item, builtin: builtin)
            plugin.languages = languages
            applyCookieChoice(&plugin)
            plugin.userFirewall = savedFirewall(plugin.id)
            plugin.installedAt = (try? Data(contentsOf: installedFile(plugin.id))).flatMap { try? JSONDecoder().decode(Date.self, from: $0) } ?? .distantPast
            return plugin
        }
    }

    private func installedFile(_ id: String) -> URL { stateDir(id).appendingPathComponent("installed.json") }

    /// The Gopeed extensions that are turned on, in the order they were installed: the order they are asked in.
    public var gopeedExtensions: [InstalledPlugin] {
        enabledPlugins.filter(\.manifest.isGopeedCompat).sorted { ($0.installedAt, $0.id) < ($1.installedAt, $1.id) }
    }

    // MARK: Reviewed permissions

    private func reviewedFile(_ id: String) -> URL { stateDir(id).appendingPathComponent("reviewed.json") }

    /// What the market reviewed for the installed version: the limit of the plugin's permissions.
    /// Nil: not from a market.
    private func reviewed(_ id: String) -> AreaPermissions? {
        (try? Data(contentsOf: reviewedFile(id))).flatMap { try? JSONDecoder().decode(AreaPermissions.self, from: $0) }
    }

    private func setReviewed(_ id: String, _ permissions: AreaPermissions?) throws {
        let file = reviewedFile(id)
        guard let permissions else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(permissions).write(to: file, options: .atomic)
    }

    /// A market's index as it is now, for the versions installed (keys are plugin ids local to the
    /// market): it may take permissions away, never add any the user has not agreed to.
    public func setReviewed(_ permissions: [String: AreaPermissions], market namespace: String) {
        var changed = false
        for (key, limit) in permissions {
            let id = namespace + "/" + key
            guard let plugin = plugin(id), !plugin.builtin else { continue }
            if let current = reviewed(id), current == limit || !limit.beyond(current).isEmpty { continue }
            guard (try? setReviewed(id, limit)) != nil else { continue }
            changed = true
        }
        if changed { reload() }
    }

    /// Copies a plugin folder into place, replacing an older version with the same id. `reviewed`:
    /// from a market, what its signed index lets the plugin do.
    @discardableResult
    public func install(from source: URL, namespace: String, reviewed: AreaPermissions? = nil) throws -> InstalledPlugin {
        let manifest = try PluginManifest.load(from: source)
        guard Self.isValidComponent(manifest.id), Self.isValidComponent(namespace), namespace != "builtin" else {
            throw PluginRegistryError.invalidID("\(namespace)/\(manifest.id)")
        }
        let target = layout.pluginsDir.appendingPathComponent(namespace).appendingPathComponent(manifest.id)
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Copied first: with no room left for the new version, the old one stays.
        let copy = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: copy) }
        try fm.copyItem(at: source, to: copy)
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try setReviewed("\(namespace)/\(manifest.id)", reviewed)
        try fm.moveItem(at: copy, to: target)
        let first = installedFile("\(namespace)/\(manifest.id)")
        if !fm.fileExists(atPath: first.path) {
            try? fm.createDirectory(at: first.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(Date()).write(to: first, options: .atomic)
        }
        reload()
        guard let installed = plugin("\(namespace)/\(manifest.id)") else {
            throw PluginRegistryError.notFound(manifest.id)
        }
        return installed
    }

    /// Deletes the plugin and all of its state. Returns the WebView data store id the caller must remove.
    @discardableResult
    public func uninstall(_ id: String) throws -> UUID? {
        guard let plugin = plugin(id) else { throw PluginRegistryError.notFound(id) }
        guard !plugin.builtin else { throw PluginRegistryError.builtinCannotBeRemoved }
        let storeID = existingWebDataStoreID(for: id)
        try FileManager.default.removeItem(at: plugin.directory)
        try? FileManager.default.removeItem(at: stateDir(id))
        try? FileManager.default.removeItem(at: layout.pluginStateDir.appendingPathComponent("conversions")
            .appendingPathComponent(plugin.namespace + "__converted-" + plugin.directory.lastPathComponent + ".json"))
        for field in plugin.manifest.settings ?? [] where field.kind == .secret {
            secrets?.setSecret(secretKey(id, field.name), nil)
        }
        storages[id] = nil
        logs[id] = nil
        reload()
        return storeID
    }

    /// Reads a plugin folder. A Gopeed extension's conversion is cached in the plugin's state folder,
    /// keyed by the conversion's version and the source files' sizes and dates.
    private func loadManifest(_ folder: URL, id: (String) -> String) -> PluginManifest? {
        let fm = FileManager.default
        let gopeedFile = folder.appendingPathComponent("manifest.json")
        let ours = folder.appendingPathComponent("plugin.json")
        guard fm.fileExists(atPath: gopeedFile.path) else { return try? PluginManifest.load(from: folder) }
        func stamp(_ url: URL) -> String {
            guard let a = try? fm.attributesOfItem(atPath: url.path) else { return "-" }
            let size = (a[.size] as? NSNumber)?.int64Value ?? 0
            let date = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(size)-\(Int(date))"
        }
        let key = "v\(GopeedConversion.version):\(stamp(gopeedFile)):\(stamp(ours))"
        let cacheName = "converted-" + folder.lastPathComponent + ".json"
        struct Cached: Codable { var key: String; var manifest: PluginManifest }
        // The plugin's id is only known after reading; cache under the folder name first.
        let probe = layout.pluginStateDir.appendingPathComponent("conversions").appendingPathComponent(
            folder.deletingLastPathComponent().lastPathComponent + "__" + cacheName)
        if let data = try? Data(contentsOf: probe), let cached = try? JSONDecoder().decode(Cached.self, from: data),
           cached.key == key {
            return cached.manifest
        }
        guard let manifest = try? PluginManifest.load(from: folder) else { return nil }
        if manifest.isGopeedCompat {
            try? fm.createDirectory(at: probe.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(Cached(key: key, manifest: manifest)).write(to: probe, options: .atomic)
        }
        return manifest
    }

    // MARK: Per-plugin state

    private func stateDir(_ id: String) -> URL {
        layout.pluginStateDir.appendingPathComponent(id.replacingOccurrences(of: "/", with: "__"))
    }

    public func storage(for id: String) -> KeyValueStore {
        if let store = storages[id] { return store }
        let store = JSONFileKeyValueStore(fileURL: stateDir(id).appendingPathComponent("storage.json"))
        storages[id] = store
        return store
    }

    /// Current setting values: the manifest defaults overlaid with what the user changed. `secret`
    /// fields come from the secret store.
    public func settingValues(for id: String) -> [String: JSONValue] {
        var values: [String: JSONValue] = [:]
        let fields = plugin(id)?.manifest.settings ?? []
        for setting in fields {
            if let v = setting.value { values[setting.name] = v }
        }
        if let data = try? Data(contentsOf: stateDir(id).appendingPathComponent("settings.json")),
           let saved = try? JSONDecoder().decode([String: JSONValue].self, from: data) {
            values.merge(saved) { _, new in new }
        }
        if let secrets {
            for field in fields where field.kind == .secret {
                if let value = secrets.secret(secretKey(id, field.name)) { values[field.name] = .string(value) }
            }
        }
        return values
    }

    /// Required fields without a value (plan section 6: the plugin then "Setup Needed"). Accounts are
    /// checked by the login window (stage 5).
    public func missingSettings(for id: String) -> [PluginField] {
        let values = settingValues(for: id)
        return (plugin(id)?.manifest.settings ?? []).filter { field in
            guard field.required == true, ![.action, .account].contains(field.kind) else { return false }
            guard let value = values[field.name] else { return true }
            return value == .null || value == .string("")
        }
    }

    private func secretKey(_ id: String, _ name: String) -> String { "plugin:\(id):\(name)" }

    /// Saves what the user changed on the settings page, together: whoever listens hears of it once.
    public func saveSettings(_ values: [String: JSONValue], for id: String) {
        let before = settingValues(for: id)
        let secret = Set(plugin(id)?.manifest.settings?.filter { $0.kind == .secret }.map(\.name) ?? [])
        let file = stateDir(id).appendingPathComponent("settings.json")
        var saved = (try? JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: file))) ?? [:]
        for (name, value) in values {
            if let secrets, secret.contains(name) {
                secrets.setSecret(secretKey(id, name), value.stringValue.flatMap { $0.isEmpty ? nil : $0 })
            } else {
                saved[name] = value
            }
        }
        if values.keys.contains(where: { secrets == nil || !secret.contains($0) }) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(saved).write(to: file, options: .atomic)
        }
        let after = settingValues(for: id)
        let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
        if !changed.isEmpty { onSettingChange?(id, SettingsChange(settings: after, changed: changed)) }
    }

    public func setSetting(_ name: String, value: JSONValue, for id: String) { saveSettings([name: value], for: id) }

    // MARK: The plugin's firewall

    /// What a plugin may reach, as it is now: its programs hold on to this while they run.
    public func policy(of id: String) -> LivePolicy {
        if let live = policies[id] { return live }
        let live = LivePolicy(plugin(id)?.networkPolicy ?? .denyAll)
        policies[id] = live
        return live
    }

    private func firewallFile(_ id: String) -> URL { stateDir(id).appendingPathComponent("firewall.json") }

    private func savedFirewall(_ id: String) -> FirewallRules {
        guard let data = try? Data(contentsOf: firewallFile(id)) else { return FirewallRules() }
        do { return try JSONDecoder().decode(FirewallRules.self, from: data) } catch {
            NSLog("[firewall] the rules of \(id) cannot be read: \(error)")
            return FirewallRules()
        }
    }

    /// The user's rules for a plugin; they stay when it is updated. What it declared comes after them.
    public func saveFirewall(_ rules: FirewallRules, for id: String) {
        guard let i = plugins.firstIndex(where: { $0.id == id }), plugins[i].userFirewall != rules else { return }
        plugins[i].userFirewall = rules
        policy(of: id).current = plugins[i].networkPolicy
        let file = firewallFile(id)
        if rules.isEmpty { try? FileManager.default.removeItem(at: file) } else {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(rules).write(to: file, options: .atomic)
        }
        onFirewallChange?(id)
    }

    /// The user's custody choice (`cookieCustodyKey`) for a plugin that allows one: what its areas
    /// that declare `cookiesAdjustable` get instead of their declared `cookies`.
    private func applyCookieChoice(_ plugin: inout InstalledPlugin) {
        guard plugin.cookieCustodyAdjustable,
              case .bool(let custody)? = preference(Self.cookieCustodyKey, for: plugin.id) else { return }
        var manifest = plugin.manifest
        let declared = manifest.permissions.cookies
        func apply(_ area: inout PluginArea?) {
            guard var a = area, a.permissions.cookiesAdjustable else { return }
            let chosen: CookieAccess = custody ? (a.permissions.cookies == .read ? .managed : a.permissions.cookies) : .read
            a.permissions.cookies = chosen
            area = a
        }
        apply(&manifest.operation)
        apply(&manifest.engine)
        apply(&manifest.runtime)
        guard manifest != plugin.manifest else { return }
        plugin.declaredCookies = declared
        plugin.manifest = manifest
    }

    public static let cookieCustodyKey = "cookieCustody"

    /// The user turns custody on or off (nil: back to what the plugin declared). Only for plugins
    /// whose manifest allows it; the plugins are read again so everyone sees the new mode.
    public func setCookieCustody(_ custody: Bool?, for id: String) {
        guard plugin(id)?.cookieCustodyAdjustable == true else { return }
        setPreference(Self.cookieCustodyKey, custody.map { .bool($0) }, for: id)
        reload()
    }

    /// The user's choices about a plugin that are not its settings (e.g. "confirm every download").
    public func preference(_ key: String, for id: String) -> JSONValue? {
        let file = stateDir(id).appendingPathComponent("preferences.json")
        let saved = (try? JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: file))) ?? [:]
        return saved[key]
    }

    public func setPreference(_ key: String, _ value: JSONValue?, for id: String) {
        let file = stateDir(id).appendingPathComponent("preferences.json")
        var saved = (try? JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: file))) ?? [:]
        saved[key] = value
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(saved).write(to: file, options: .atomic)
    }

    /// Each plugin's state folder is in it.
    public var statesFolder: URL { layout.pluginStateDir }

    /// A file of the plugin's own state (e.g. the browser's tabs), in its state folder.
    public func stateFile(_ name: String, for id: String) -> URL {
        stateDir(id).appendingPathComponent(name)
    }

    /// Stable id for the plugin's own `WKWebsiteDataStore(forIdentifier:)`.
    public func webDataStoreID(for id: String) -> UUID {
        if let existing = existingWebDataStoreID(for: id) { return existing }
        let new = UUID()
        let file = stateDir(id).appendingPathComponent("webstore-id")
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? new.uuidString.write(to: file, atomically: true, encoding: .utf8)
        return new
    }

    private func existingWebDataStoreID(for id: String) -> UUID? {
        let file = stateDir(id).appendingPathComponent("webstore-id")
        return (try? String(contentsOf: file, encoding: .utf8)).flatMap { UUID(uuidString: $0) }
    }

    static func isValidComponent(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && s != "." && s != ".." &&
            s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) }
    }
}
