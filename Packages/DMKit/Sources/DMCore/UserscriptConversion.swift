import Foundation

/// A userscript's `// ==UserScript==` block: `// @key value` lines, in order. Keys may repeat
/// (`@match`) and may carry a locale (`@name:zh-TW`).
public struct UserscriptMetadata: Sendable {
    public var entries: [(key: String, value: String)]
    /// The block as written, for `GM_info.scriptMetaStr`.
    public var block: String

    public func values(_ key: String) -> [String] { entries.filter { $0.key == key }.map(\.value) }
    public func first(_ key: String) -> String? { entries.first { $0.key == key }?.value }
    public func has(_ key: String) -> Bool { entries.contains { $0.key == key } }

    /// `@name:ja`, `@name:zh-TW`, ...: the values by language.
    public func translations(_ key: String) -> [String: String] {
        var found: [String: String] = [:]
        for entry in entries where entry.key.hasPrefix(key + ":") && !entry.value.isEmpty {
            let tag = String(entry.key.dropFirst(key.count + 1)).replacingOccurrences(of: "_", with: "-")
            if LanguageTag.isValid(tag), found[tag] == nil { found[tag] = entry.value }
        }
        return found
    }

    public static func parse(_ source: String) -> UserscriptMetadata? {
        var entries: [(key: String, value: String)] = []
        var lines: [Substring] = []
        var inside = false
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inside {
                if trimmed.hasPrefix("//"), trimmed.contains("==UserScript==") { inside = true; lines.append(line) }
                continue
            }
            lines.append(line)
            if trimmed.hasPrefix("//"), trimmed.contains("==/UserScript==") {
                return UserscriptMetadata(entries: entries, block: lines.joined(separator: "\n"))
            }
            guard trimmed.hasPrefix("//") else { continue }
            let body = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard body.hasPrefix("@") else { continue }
            let rest = body.dropFirst()
            let end = rest.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? rest.endIndex
            let key = String(rest[..<end])
            let value = rest[end...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { entries.append((key, value)) }
        }
        return nil
    }
}

/// What the conversion keeps from a userscript, for `GM_info` and the plugin's page.
public struct UserscriptCompat: Codable, Hashable, Sendable {
    /// The `.user.js` file in the plugin folder.
    public var file: String
    public var name: String
    public var namespace: String?
    public var version: String?
    public var description: String?
    public var author: String?
    public var license: String?
    /// `@run-at` as written (the script's `runAt` is what we do with it).
    public var runAt: String?
    public var grants: [String]
    public var connects: [String]
    /// `@require` URLs.
    public var requires: [String]
    /// `@resource` names and URLs.
    public var resources: [String: String]
    /// The metadata block, for `GM_info.scriptMetaStr`.
    public var metaBlock: String
    /// `@unwrap`: the script goes into the page as it is, without the `GM_*` and without a wrapper.
    public var unwrap: Bool?
    /// `@sandbox` as written (`raw`, `JavaScript`, `DOM`).
    public var sandbox: String?
    /// What the script tells about itself, for the install screen and the plugin's page:
    /// `@antifeature` (`ads`, `tracking`, `miner` and a reason), `@tag`, `@icon`, `@supportURL`, `@copyright`.
    public var antifeatures: [String]?
    public var tags: [String]?
    public var icon: String?
    public var supportURL: String?
    public var copyright: String?

    public init(file: String, name: String, namespace: String? = nil, version: String? = nil,
                description: String? = nil, author: String? = nil, license: String? = nil, runAt: String? = nil,
                grants: [String] = [], connects: [String] = [], requires: [String] = [],
                resources: [String: String] = [:], metaBlock: String = "") {
        self.file = file
        self.name = name
        self.namespace = namespace
        self.version = version
        self.description = description
        self.author = author
        self.license = license
        self.runAt = runAt
        self.grants = grants
        self.connects = connects
        self.requires = requires
        self.resources = resources
        self.metaBlock = metaBlock
    }
}

public enum UserscriptConversionError: Error, LocalizedError {
    case noScript
    case noMetadata(String)

    public var errorDescription: String? {
        switch self {
        case .noScript: return L("There is no .user.js file in the folder")
        case .noMetadata(let file): return L("\(file) has no ==UserScript== block")
        }
    }
}

/// Turns a userscript (Tampermonkey / Violentmonkey / Greasemonkey) into a script plugin (plan
/// section 14, userscript compatibility). Like `GopeedConversion` it runs on the device when the plugin is
/// installed or loaded; the `.user.js` file stays as it is.
///
/// Input: the `.user.js` and, for a market plugin, the record the market signed (`plugin.json`:
/// id, reviewed permissions, features this version does not have). `@require` files are fetched and
/// pinned by the market as `require/<fnv1a64 of the URL>.js`; nothing is fetched on the device.
///
/// - `@match`, `@include`, `@exclude`, `@exclude-match` become the script's rules.
/// - `@run-at`: `document-start` -> `start`; `document-end`, `document-idle` (the default) and
///   `document-body` -> `end`; `context-menu` -> `menu` (an item in the browser's "Userscripts" menu).
/// - `window.close`, `window.focus`, `window.onurlchange` go through the app: the script's own tab.
/// - `@noframes` -> main frame only; otherwise frames too (as in Tampermonkey).
/// - World: only grants that need no app (`builtinGrants`, `unsafeWindow`) -> the page's world, where
///   `unsafeWindow` is `window`. Grants that go through the app (`bridgedGrants`) -> the plugin's own
///   world, unless the script also wants `unsafeWindow`: then the page's world too, with the app's
///   channel under a random name (plan section 14, `unsafeWindow`). `@inject-into page` / `content`
///   (Violentmonkey) and `@sandbox raw` / `JavaScript` (page) / `DOM` (own world) (Tampermonkey)
///   decide it directly. `@unwrap` -> the page's world, as it is: no `GM_*`, no wrapper.
/// - `@match` / `@exclude-match` are read as Tampermonkey reads them (`UserscriptMatch`).
/// - `@run-in`: a script only for incognito tabs (or containers) never runs: Indium has neither.
/// - `@connect` becomes the network permission when there is no reviewed one (a domain covers its
///   subdomains, as in Tampermonkey). A side-loaded script that makes requests and lists no
///   `@connect` may reach any site, like a side-loaded Gopeed extension.
/// - `@resource` files are pinned by the market like `@require` (`resource/<fnv1a64>`).
/// - Grants this version does not have are listed in `unsupported`.
public enum UserscriptConversion {
    public static let compat = "userscript@1"
    /// Bumped when the output changes.
    public static let version = 3

    /// Grants that need no bridge to the app: they work in either world.
    public static let builtinGrants: Set<String> = [
        "none", "GM_info", "GM.info", "GM_addStyle", "GM.addStyle", "GM_addElement", "GM.addElement", "GM_log",
        "GM_getResourceText", "GM.getResourceText", "GM_getResourceURL", "GM.getResourceUrl", "GM.getResourceURL",
    ]
    /// Grants that keep a script in the page's world.
    static let pageGrants: Set<String> = builtinGrants.union(["unsafeWindow"])
    public static let storageGrants: Set<String> = [
        "GM_getValue", "GM_setValue", "GM_deleteValue", "GM_listValues",
        "GM.getValue", "GM.setValue", "GM.deleteValue", "GM.listValues",
        "GM_getValues", "GM_setValues", "GM_deleteValues", "GM.getValues", "GM.setValues", "GM.deleteValues",
        "GM_addValueChangeListener", "GM_removeValueChangeListener",
    ]
    public static let requestGrants: Set<String> = ["GM_xmlhttpRequest", "GM.xmlHttpRequest", "GM.xmlhttpRequest"]
    public static let downloadGrants: Set<String> = ["GM_download", "GM.download"]
    public static let tabGrants: Set<String> = ["GM_openInTab", "GM.openInTab"]
    public static let menuGrants: Set<String> = ["GM_registerMenuCommand", "GM.registerMenuCommand",
                                                 "GM_unregisterMenuCommand", "GM.unregisterMenuCommand"]
    public static let notificationGrants: Set<String> = ["GM_notification", "GM.notification"]
    public static let clipboardGrants: Set<String> = ["GM_setClipboard", "GM.setClipboard"]
    /// Data a script keeps per tab while the tab is open.
    public static let tabDataGrants: Set<String> = ["GM_getTab", "GM.getTab", "GM_saveTab", "GM.saveTab",
                                                    "GM_getTabs", "GM.getTabs"]
    /// The tab the script runs in: close it, show it, hear when its address changes without a reload.
    public static let windowGrants: Set<String> = ["window.close", "window.focus", "window.onurlchange"]
    /// The cookies of the browser the script is attached to (`UserscriptCookies`).
    public static let cookieGrants: Set<String> = ["GM_cookie", "GM.cookie", "GM_cookie.list", "GM_cookie.set", "GM_cookie.delete"]
    /// The tab's mute state and whether it plays (Tampermonkey's `GM_audio`, near enough on iOS).
    public static let audioGrants: Set<String> = ["GM_audio", "GM.audio"]
    /// Grants that go through the app (`UserscriptChannel` in the app).
    public static let bridgedGrants: Set<String> = storageGrants.union(requestGrants).union(downloadGrants)
        .union(tabGrants).union(menuGrants).union(notificationGrants).union(clipboardGrants)
        .union(tabDataGrants).union(windowGrants).union(cookieGrants).union(audioGrants)

    /// The rules as the script wrote them (`@match`, `@include`; `@exclude-match`, `@exclude`), for
    /// people to read: the converted ones may be regular expressions (`UserscriptMatch`).
    public static func writtenRules(_ info: UserscriptCompat) -> (includes: [String], excludes: [String])? {
        guard let meta = UserscriptMetadata.parse(info.metaBlock) else { return nil }
        return (meta.values("match") + meta.values("include"), meta.values("exclude-match") + meta.values("exclude"))
    }

    /// Whether a script with these grants needs the app's channel.
    public static func needsBridge(_ grants: [String]) -> Bool { grants.contains { bridgedGrants.contains($0) } }

    /// The `.user.js` file the folder holds (the first by name).
    public static func scriptFile(in directory: URL) -> String? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.lowercased().hasSuffix(".user.js") }.sorted().first
    }

    /// Where the market puts a pinned `@require`.
    public static func requireFile(for url: String) -> String { "require/" + fnv1a64(url) + ".js" }

    /// Where the market puts a pinned `@resource` (any type; the app guesses it from the URL).
    public static func resourceFile(for url: String) -> String { "resource/" + fnv1a64(url) }

    /// The script's icon (`@icon` and the names other managers read), which the market fetches like
    /// a `@resource` into `resourceFile(for:)`.
    public static func iconURL(_ meta: UserscriptMetadata) -> String? {
        for key in ["icon", "iconURL", "defaulticon", "icon64", "icon64URL"] {
            if let value = meta.first(key), !value.isEmpty { return value }
        }
        return nil
    }

    /// `@connect` values as host patterns: a domain covers its subdomains (Tampermonkey); `*` is any
    /// site; `self` is left out (the page's own site is always allowed, `UserscriptRules`).
    public static func connectPatterns(_ connects: [String]) -> [HostPattern] {
        connects.compactMap { raw in
            let host = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if host.isEmpty || host == "self" { return nil }
            if host == "*" || host.hasPrefix("*.") || host == "localhost" || !host.contains(".") { return HostPattern(host) }
            if host.allSatisfy({ $0.isNumber || $0 == "." }) || host.contains(":") { return HostPattern(host) } // an IP
            return HostPattern("*." + host)
        }
    }

    public static func convert(directory: URL, record: PluginManifest?) throws -> PluginManifest {
        guard let file = scriptFile(in: directory) else { throw UserscriptConversionError.noScript }
        let source = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
        guard let meta = UserscriptMetadata.parse(source) else { throw UserscriptConversionError.noMetadata(file) }
        return convert(meta, file: file, record: record, source: source) { relative in
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(relative).path)
        }
    }

    /// The `GM_*` / `GM.*` names and `unsafeWindow` a script mentions. Used when it has no `@grant`
    /// line: Tampermonkey then grants what the script uses.
    public static func usedGrants(in source: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"\b(GM_[A-Za-z]+|GM\.[A-Za-z]+|unsafeWindow)\b"#) else { return [] }
        var seen: [String] = []
        for match in re.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let range = Range(match.range(at: 1), in: source) else { continue }
            let name = String(source[range])
            if !seen.contains(name) { seen.append(name) }
        }
        return seen
    }

    /// - Parameters:
    ///   - source: the script, to see which `GM_*` it uses when it has no `@grant` line.
    ///   - exists: whether a file is in the plugin folder (a pinned `@require`).
    public static func convert(_ meta: UserscriptMetadata, file: String, record: PluginManifest?,
                               source: String = "", exists: (String) -> Bool) -> PluginManifest {
        let rawName = meta.first("name") ?? file
        let declared = meta.values("grant").flatMap { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }) }.map(String.init)
        let unwrap = meta.has("unwrap")
        let written = meta.has("grant") ? declared : usedGrants(in: source)
        // `@unwrap`: Tampermonkey gives the script nothing.
        let grants = unwrap ? [] : written
        let connects = meta.values("connect")
        var unsupported: [String] = []
        if unwrap {
            for grant in written where grant != "none" && !unsupported.contains(grant) { unsupported.append(grant) }
        }

        // World
        let sandbox = meta.first("sandbox")
        let world: String?
        switch (unwrap, meta.first("inject-into")?.lowercased(), sandbox?.lowercased()) {
        case (true, _, _), (_, "page", _): world = "page"
        case (_, "content", _): world = nil
        case (_, _, "raw"), (_, _, "javascript"): world = "page"
        case (_, _, "dom"): world = nil
        default: world = Set(grants).isSubset(of: pageGrants) || grants.contains("unsafeWindow") ? "page" : nil
        }
        if world == nil, grants.contains("unsafeWindow") { unsupported.append("unsafeWindow") }
        for grant in grants where !pageGrants.contains(grant) && !bridgedGrants.contains(grant) && !unsupported.contains(grant) {
            unsupported.append(grant)
        }

        // When
        let runAtRaw = meta.first("run-at")
        let runAt: String
        switch runAtRaw?.lowercased() {
        case "document-start": runAt = "start"
        case "context-menu": runAt = "menu" // the "Userscripts" menu runs it on the page (Tampermonkey 5.6 too)
        default: runAt = "end"
        }

        // Pinned @require files
        var requires: [String] = []
        for url in meta.values("require") {
            let pinned = requireFile(for: url)
            if exists(pinned) { requires.append(pinned) } else { unsupported.append("@require " + url) }
        }
        var resources: [String: String] = [:]
        for line in meta.values("resource") {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let name = String(parts[0]), url = parts[1].trimmingCharacters(in: .whitespaces)
            resources[name] = url
            if !exists(resourceFile(for: url)) { unsupported.append("@resource " + name) }
        }

        var matches: [String] = [], includes = meta.values("include")
        var excludes = meta.values("exclude"), excludeMatches: [String] = []
        for raw in meta.values("match") {
            switch UserscriptMatch.rule(raw) {
            case .pattern(let pattern): matches.append(pattern)
            case .regex(let regex): includes.append(regex)
            case nil: unsupported.append("@match " + raw)
            }
        }
        for raw in meta.values("exclude-match") {
            switch UserscriptMatch.rule(raw) {
            case .pattern(let pattern): excludeMatches.append(pattern)
            case .regex(let regex): excludes.append(regex)
            case nil: unsupported.append("@exclude-match " + raw)
            }
        }
        // `@run-in`: only `normal-tabs` (and Firefox's default container) are tabs Indium has.
        let runIn = meta.values("run-in").flatMap { $0.split(whereSeparator: { $0 == " " || $0 == "," }) }.map { $0.lowercased() }
        if !runIn.isEmpty, !runIn.contains("normal-tabs"), !runIn.contains("firefox-default") {
            unsupported.append("@run-in " + runIn.joined(separator: " "))
            matches = []
            includes = []
        }
        var script = PluginPageScript(matches: matches, file: file, runAt: runAt,
                                      frames: meta.has("noframes") ? "main" : "all")
        if !includes.isEmpty { script.includes = includes }
        if !excludes.isEmpty { script.excludes = excludes }
        if !excludeMatches.isEmpty { script.excludeMatches = excludeMatches }
        if !requires.isEmpty { script.requires = requires }

        // Permissions: the reviewed ones, else what the script declares.
        let reviewed = record?.operation?.permissions
        var connectHosts = connectPatterns(connects)
        if record == nil, connectHosts.isEmpty, !connects.contains(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "self" }),
           grants.contains(where: { requestGrants.contains($0) }) {
            connectHosts = [HostPattern("*")]
        }
        var permissions = AreaPermissions(network: reviewed?.network ?? connectHosts)
        permissions.storage = grants.contains { storageGrants.contains($0) }
        permissions.tasks = grants.contains { downloadGrants.contains($0) }
        permissions.web = WebPermissions(navigate: [], script: world)
        var area = PluginArea(env: "web", permissions: permissions)
        area.scripts = [script]

        let namespace = meta.first("namespace")
        var compatInfo = UserscriptCompat(
            file: file, name: rawName, namespace: namespace, version: meta.first("version"),
            description: meta.first("description"), author: meta.first("author"), license: meta.first("license"),
            runAt: runAtRaw, grants: grants, connects: connects, requires: meta.values("require"),
            resources: resources, metaBlock: String(meta.block.prefix(65_536)))
        if unwrap { compatInfo.unwrap = true }
        compatInfo.sandbox = sandbox
        let antifeatures = meta.values("antifeature").filter { !$0.isEmpty }
        if !antifeatures.isEmpty { compatInfo.antifeatures = antifeatures }
        let tags = meta.values("tag").flatMap { $0.split(separator: " ") }.map(String.init)
        if !tags.isEmpty { compatInfo.tags = tags }
        let iconURL = iconURL(meta)
        compatInfo.icon = iconURL
        compatInfo.supportURL = meta.first("supportURL")
        compatInfo.copyright = meta.first("copyright")
        let iconFile = iconURL.map(resourceFile(for:)).flatMap { exists($0) ? $0 : nil }
        let merged = (record?.unsupported ?? []) + unsupported.filter { !(record?.unsupported ?? []).contains($0) }
        let ownName = record.map(\.name).flatMap { $0 == record?.id ? nil : $0 }
        var manifest = PluginManifest(
            id: record?.id ?? "userscript-" + fnv1a64((namespace ?? "") + "\n" + rawName),
            name: ownName ?? rawName,
            version: record?.version ?? meta.first("version") ?? "0",
            author: record?.author ?? meta.first("author"),
            summary: record?.summary ?? meta.first("description").flatMap { $0.isEmpty ? nil : $0 },
            icon: record?.icon ?? iconFile,
            homepage: record?.homepage ?? meta.first("homepageURL") ?? meta.first("homepage") ?? meta.first("website")
                ?? meta.first("source"),
            type: .script,
            operation: area,
            compat: compat,
            unsupported: merged.isEmpty ? nil : merged,
            userscript: compatInfo)
        manifest.language = record?.language
        manifest.defaultLanguage = record?.defaultLanguage
        manifest.locales = record?.locales
        manifest.addTranslations(of: meta, name: ownName == nil, summary: record?.summary == nil)
        return manifest
    }

    /// FNV-1a, 64 bits, as 16 hex digits: a stable name that needs no crypto library.
    static func fnv1a64(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }
}

extension PluginManifest {
    /// A script's `@name:ja`, `@description:zh-TW`, ... as this plugin's languages. A text the store wrote itself
    /// (`name`, `summary`: false) takes the place of the script's in every language.
    public mutating func addTranslations(of meta: UserscriptMetadata, name: Bool, summary: Bool) {
        var texts = locales ?? [:]
        for (tag, value) in name ? meta.translations("name") : [:] where texts[tag]?.name == nil {
            texts[tag, default: PluginTexts()].name = value
        }
        for (tag, value) in summary ? meta.translations("description") : [:] where texts[tag]?.summary == nil {
            texts[tag, default: PluginTexts()].summary = value
        }
        locales = texts.isEmpty ? nil : texts
    }
}
