import Foundation

/// Turns a Gopeed extension into an ordinary task plugin (plan section 14). Only the manifest is
/// converted; the JS files stay as they are. It runs on the device when a plugin is installed or
/// loaded, for market and locally installed extensions alike; the result is a cache, not plugin content.
///
/// Input: the extension's `manifest.json` and, for a market plugin, the record the market signed
/// (`plugin.json`: id, reviewed permissions, fields the reviewer marked as `secret`, features this
/// version does not have). Output:
///
/// - `onResolve`, `onStart`, `onError` and `onDone` stay with the extension's scripts (`gopeed`): the app's own Task
///   `builtin/gopeed` runs those of every extension a link or a task matches. The extension has no Task of its own.
/// - `settings[]` become declared fields of the same format.
/// - The area its scripts run in gets the `gopeed` module, the reviewed network hosts and the key-value storage.
///   Scripts that use `runtime.webview` get `web` (`script: "page"`), and `cookies: "read"` when they
///   use its cookie API.
public enum GopeedConversion {
    public static let compat = "gopeed@2"
    /// Bumped when the output changes, so cached conversions are made again.
    public static let version = 4

    public static func convert(directory: URL, record: PluginManifest?) throws -> PluginManifest {
        let gopeed = try GopeedManifestSummary.load(from: directory)
        return convert(gopeed, record: record) { entry in
            let url = directory.appendingPathComponent(entry).standardizedFileURL
            guard url.path.hasPrefix(directory.standardizedFileURL.path) else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }
    }

    /// - Parameter source: reads a script entry (to see whether it uses the web view and its cookies).
    public static func convert(_ gopeed: GopeedManifestSummary, record: PluginManifest?,
                               source: (String) -> String?) -> PluginManifest {
        let scripts = (gopeed.scripts ?? []).map {
            GopeedCompat.Script(event: $0.event, urls: $0.match?.urls ?? [], labels: $0.match?.labels ?? [], entry: $0.entry)
        }
        var texts: [String: String] = [:]
        for entry in Set(scripts.map(\.entry)) { texts[entry] = source(entry) ?? "" }
        let usesWebView = texts.values.contains { $0.contains("webview") }
        let usesCookies = usesWebView && texts.values.contains { $0.contains("getCookies") || $0.contains("setCookie") }

        // Reviewed permissions come from the market record. A locally installed extension without a
        // record may connect anywhere: only the full build installs those.
        let reviewed = record?.operation?.permissions ?? record?.engine?.permissions
        let network = reviewed?.network ?? [HostPattern("*")]
        var permissions = AreaPermissions(network: network, tasks: true, storage: true)
        if usesWebView {
            permissions.web = WebPermissions(navigate: reviewed?.navigate.isEmpty == false ? reviewed!.navigate : network, script: "page")
            permissions.cookies = usesCookies ? .read : .none
        }
        var manifest = PluginManifest(
            id: record?.id ?? sanitizedID(gopeed.identity),
            name: record.map(\.name).flatMap { $0 == record?.id ? nil : $0 } ?? gopeed.title ?? gopeed.name,
            version: record?.version ?? gopeed.version ?? "0",
            author: record?.author ?? gopeed.author,
            summary: record?.summary ?? gopeed.description,
            icon: record?.icon ?? gopeed.icon,
            homepage: record?.homepage ?? gopeed.homepage,
            type: .task,
            operation: PluginArea(env: "js", modules: ["gopeed"], permissions: permissions),
            settings: fields(gopeed.settings ?? [], reviewed: record?.settings ?? []),
            compat: compat,
            gopeed: GopeedCompat(name: gopeed.name, author: gopeed.author, title: gopeed.title,
                                 version: gopeed.version, scripts: scripts),
            unsupported: record?.unsupported)
        // Gopeed's format has no language, and more than half of the extensions out there are not in English:
        // unknown unless whoever ported it said so.
        manifest.language = record?.language
        manifest.defaultLanguage = record?.defaultLanguage
        manifest.locales = record?.locales
        return manifest
    }

    /// Gopeed's settings, with the types the reviewer set (a pasted cookie or token becomes `secret`).
    static func fields(_ settings: [PluginField], reviewed: [PluginField]) -> [PluginField]? {
        guard !settings.isEmpty else { return nil }
        return settings.map { setting in
            var field = setting
            if let marked = reviewed.first(where: { $0.name == setting.name }) {
                field.type = marked.type
                if let description = marked.description { field.description = description }
            }
            return field
        }
    }

    /// "author@name" -> "author.name", keeping only characters a plugin id may have.
    static func sanitizedID(_ identity: String) -> String {
        let mapped = identity.replacingOccurrences(of: "@", with: ".").unicodeScalars.map { scalar -> String in
            CharacterSet.alphanumerics.contains(scalar) || "-_.".unicodeScalars.contains(scalar) ? String(scalar) : "-"
        }.joined()
        return String(mapped.prefix(64))
    }
}
