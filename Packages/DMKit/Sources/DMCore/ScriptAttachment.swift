import Foundation

/// `operation.browser.attach`: which script plugins may run in this browser (user decision
/// 2026-12-21, plan section 14 userscript compatibility). A host lists them as loading by themselves (`auto`)
/// or only after the user ticks them in the browser's "Userscripts" menu (`manual`):
///
/// ```json
/// "attach": { "auto": ["official/yt-tweaks"], "manual": "*" }
/// ```
///
/// `"*"` is every script plugin; a list holds full plugin ids or `<market>/*`. An id in both lists
/// is `auto`. No `attach`: the browser runs no script plugins.
public struct BrowserAttach: Codable, Hashable, Sendable {
    public var auto: AttachList?
    public var manual: AttachList?

    public init(auto: AttachList? = nil, manual: AttachList? = nil) {
        self.auto = auto
        self.manual = manual
    }

    public func mode(for pluginID: String) -> AttachMode? {
        if auto?.contains(pluginID) == true { return .auto }
        if manual?.contains(pluginID) == true { return .manual }
        return nil
    }
}

public enum AttachMode: String, Codable, Hashable, Sendable {
    /// Runs without asking; the user can still turn it off in the menu.
    case auto
    /// Listed in the menu, off until the user ticks it.
    case manual
}

/// `"*"` or a list of full plugin ids and `<market>/*` entries.
public enum AttachList: Codable, Hashable, Sendable {
    case all
    case only([String])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let one = try? c.decode(String.self) {
            self = one == "*" ? .all : .only([one])
        } else {
            let list = try c.decode([String].self)
            self = list.contains("*") ? .all : .only(list)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .all: try c.encode("*")
        case .only(let ids): try c.encode(ids)
        }
    }

    public func contains(_ pluginID: String) -> Bool {
        switch self {
        case .all:
            return true
        case .only(let entries):
            return entries.contains { entry in
                entry == pluginID || (entry.hasSuffix("/*") && pluginID.hasPrefix(String(entry.dropLast())))
            }
        }
    }
}

/// A script plugin a host browser lets run, as the "Userscripts" menu lists it.
public struct AttachableScript: Identifiable, Hashable, Sendable {
    public var plugin: InstalledPlugin
    /// What the host declared.
    public var declared: AttachMode
    /// What applies: a revoked script no longer loads by itself (plan section 14; a proposal the
    /// user has to confirm). The user can still tick it.
    public var mode: AttachMode
    public var revoked: Bool

    public var id: String { plugin.id }

    /// On or off for a page: the user's choice for this host, else on when it loads by itself.
    public func isOn(choice: Bool?) -> Bool { choice ?? (mode == .auto) }

    public func applies(to url: URL) -> Bool {
        plugin.manifest.attachedScripts.contains { $0.applies(to: url) }
    }
}

public enum ScriptAttachment {
    /// The preference key (on the host) that keeps the user's choice for one script.
    public static func choiceKey(_ scriptID: String) -> String { "attach." + scriptID }

    /// The script plugins `host`'s browser lets run, by name. `plugins` should be the enabled ones.
    public static func available(for host: InstalledPlugin, among plugins: [InstalledPlugin],
                                 isRevoked: (String) -> Bool) -> [AttachableScript] {
        guard let attach = host.manifest.operation?.browser?.attach else { return [] }
        return plugins.compactMap { plugin -> AttachableScript? in
            guard plugin.id != host.id, plugin.manifest.type == .script, !plugin.manifest.attachedScripts.isEmpty,
                  let declared = attach.mode(for: plugin.id) else { return nil }
            let revoked = isRevoked(plugin.id)
            return AttachableScript(plugin: plugin, declared: declared, mode: revoked ? .manual : declared, revoked: revoked)
        }
        .sorted { $0.plugin.manifest.name.localizedStandardCompare($1.plugin.manifest.name) == .orderedAscending }
    }
}
