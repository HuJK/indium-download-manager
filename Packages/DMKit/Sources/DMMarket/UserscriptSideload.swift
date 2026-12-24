import DMCore
import Foundation

/// The full build's side-loaded userscripts (plan section 14, userscript compatibility): what a `.user.js`
/// brings before the user says yes, where it came from, and what an update changes. Nothing here
/// is reviewed by a market; the user decides, with the same facts a reviewer would see.
public enum UserscriptSideload {
    /// Where a side-loaded script came from, kept in its folder: updates are looked for there when
    /// the script names no `@updateURL` / `@downloadURL`.
    public struct Origin: Codable, Equatable, Sendable {
        public var url: String?
        public init(url: String?) { self.url = url }
        public static let file = "indium-origin.json"

        public static func read(in folder: URL) -> Origin? {
            (try? Data(contentsOf: folder.appendingPathComponent(file))).flatMap { try? JSONDecoder().decode(Origin.self, from: $0) }
        }
    }

    public struct Prepared: Sendable {
        public var manifest: PluginManifest
        /// `@require`, `@resource` and `@icon`, fetched and checked.
        public var files: [UserscriptPacker.File]
        public var meta: UserscriptMetadata
    }

    /// The largest `.user.js` the app takes.
    public static let maxScriptBytes = 8 << 20

    /// Writes the script (and where it came from) into `stage`, fetches its files once, and reads it
    /// the way the app will. Files are checked against the hashes in their URLs; ones without a hash
    /// are listed for the user (`UserscriptPacker.File.pin`).
    public static func prepare(source: String, fileName: String, origin: URL?, stage: URL,
                               fetch: UserscriptPacker.Fetch) throws -> Prepared {
        guard source.utf8.count <= maxScriptBytes else { throw UserscriptPackError.tooLarge(url: fileName, limit: maxScriptBytes) }
        guard let meta = UserscriptMetadata.parse(source) else { throw UserscriptPackError.noMetadata(fileName) }
        let fm = FileManager.default
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data(source.utf8).write(to: stage.appendingPathComponent(scriptName(fileName)), options: .atomic)
        if let origin {
            try JSONEncoder().encode(Origin(url: origin.absoluteString)).write(to: stage.appendingPathComponent(Origin.file))
        }
        let (files, _) = try UserscriptPacker.fetchFiles(meta, into: stage, pins: nil,
                                                         options: .init(allowUnpinned: true), fetch: fetch)
        let manifest: PluginManifest
        do {
            manifest = try PluginManifest.load(from: stage)
        } catch {
            throw UserscriptPackError.notLoadable(String(describing: error))
        }
        guard manifest.type == .script, manifest.userscript != nil else {
            throw UserscriptPackError.notLoadable("the app does not read it as a userscript")
        }
        return Prepared(manifest: manifest, files: files, meta: meta)
    }

    /// A file name the folder can hold, ending in `.user.js`.
    static func scriptName(_ name: String) -> String {
        var base = (name as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "_")
        while base.hasPrefix(".") { base.removeFirst() }
        if base.isEmpty { base = "script" }
        return base.lowercased().hasSuffix(".user.js") ? base : base + ".user.js"
    }

    /// Whether a link is a userscript to offer for installing (the full build's browsers).
    public static func isUserscriptLink(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.path.lowercased().hasSuffix(".user.js")
    }

    /// Where to look for a newer version and where to get it, as Tampermonkey does: `@updateURL`
    /// (often a `.meta.js`), `@downloadURL`, else where the script came from. `none` turns it off.
    public static func updateURLs(_ meta: UserscriptMetadata, origin: Origin?) -> (check: URL, download: URL)? {
        func url(_ text: String?) -> URL? {
            guard let text = text?.trimmingCharacters(in: .whitespaces), text.lowercased() != "none",
                  let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return url
        }
        if meta.first("downloadURL")?.trimmingCharacters(in: .whitespaces).lowercased() == "none" { return nil }
        let update = url(meta.first("updateURL"))
        let download = url(meta.first("downloadURL"))
            ?? update.flatMap { $0.path.lowercased().hasSuffix(".meta.js") ? nil : $0 }
            ?? url(origin?.url)
        guard let download else { return nil }
        return (update ?? download, download)
    }

    public static func isNewer(_ remote: String, than local: String) -> Bool {
        PluginVersion.compare(remote, local) == .orderedDescending
    }

    /// What an update asks for beyond what the user agreed to (plan section 14: the user confirms changed permissions).
    /// Empty: it may replace the old version without asking.
    public static func changes(from old: PluginManifest, to new: PluginManifest) -> [String] {
        var out: [String] = []
        let grants = Set(new.userscript?.grants ?? []).subtracting(old.userscript?.grants ?? []).sorted()
        if !grants.isEmpty { out.append(L("New functions (@grant): \(grants.joinedAsList())")) }
        func rules(_ manifest: PluginManifest) -> Set<String> {
            if let info = manifest.userscript, let written = UserscriptConversion.writtenRules(info) { return Set(written.includes) }
            return Set(manifest.attachedScripts.flatMap { $0.matches + ($0.includes ?? []) })
        }
        let sites = rules(new).subtracting(rules(old)).sorted()
        if !sites.isEmpty { out.append(L("New sites it runs on: \(sites.joinedAsList())")) }
        let hosts = Set(new.permissions.network.map(\.raw)).subtracting(old.permissions.network.map(\.raw)).sorted()
        if !hosts.isEmpty { out.append(L("New connections (@connect): \(hosts.joinedAsList())")) }
        func requires(_ manifest: PluginManifest) -> Set<String> { Set(manifest.attachedScripts.flatMap { $0.requires ?? [] }) }
        let code = requires(new).subtracting(requires(old)).count
        if code > 0 { out.append(L("New external code (@require): \(count: code) files")) }
        let page = { (m: PluginManifest) in m.operation?.permissions.web?.script == "page" }
        if page(new), !page(old) { out.append(L("Now runs in the page's own context (the page can see it)")) }
        return out
    }
}
