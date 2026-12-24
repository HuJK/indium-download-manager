#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import DMCore
import Foundation

/// Makes a market bundle from a userscript and describes it for reviewers (plan section 14,
/// userscript compatibility, step 5). The registry entry's source holds the `.user.js` as its author wrote it;
/// CI stages it (no build command runs) and then this:
///
/// 1. fetches every `@require` and `@resource`, checks it against the hashes in its URL (`#sha256=...`,
///    the subresource integrity of Tampermonkey and Violentmonkey) and the entry's `pins`, and writes
///    it where the app looks (`UserscriptConversion.requireFile` / `resourceFile`). Copies committed
///    to the source are deleted first: only what was fetched and checked goes in;
/// 2. writes the market record `plugin.json`: id, version, compat and the reviewed permissions;
/// 3. converts the result the way the app does, so a bundle the app cannot load never ships;
/// 4. writes the review report (Markdown, Traditional Chinese).
///
/// A file pinned by neither hash can change between review and publish, so publishing refuses it.
/// A review (`allowUnpinned`) lists it with the hash to pin instead.
public enum UserscriptPacker {
    /// Downloads a URL (no fragment), refusing more than `limit` bytes.
    public typealias Fetch = (_ url: URL, _ limit: Int) throws -> Data

    public struct Options: Sendable {
        /// Review: list unpinned files in the report instead of failing.
        public var allowUnpinned: Bool
        public var maxRequireBytes: Int
        public var maxRequireTotal: Int
        /// The app writes every `@resource` into each page the script runs on.
        public var maxResourceTotal: Int

        public init(allowUnpinned: Bool = false, maxRequireBytes: Int = 8 << 20, maxRequireTotal: Int = 16 << 20,
                    maxResourceTotal: Int = UserscriptRules.maxResourceBytes) {
            self.allowUnpinned = allowUnpinned
            self.maxRequireBytes = maxRequireBytes
            self.maxRequireTotal = maxRequireTotal
            self.maxResourceTotal = maxResourceTotal
        }
    }

    /// What vouches for a fetched file's content.
    public enum Pin: String, Sendable {
        /// A `#sha256=` (or sha384, sha512) in the URL the script wrote.
        case integrity
        /// The registry entry's `pins`.
        case registry
        case none
    }

    public struct File: Sendable {
        /// "@require" or "@resource <name>".
        public var kind: String
        /// As the script wrote it, fragment included.
        public var url: String
        /// In the bundle.
        public var path: String
        public var size: Int
        public var sha256: String
        public var pin: Pin
        public var hints: [String]
    }

    public struct Result {
        public var manifest: PluginManifest
        /// The `.user.js` file.
        public var script: String
        public var files: [File]
        /// What the report asks reviewers to look at.
        public var warnings: [String]
        public var report: String
    }

    public static func pack(stage: URL, entry: RegistryEntry, options: Options = Options(), fetch: Fetch) throws -> Result {
        let fm = FileManager.default
        guard let port = entry.port, entry.isUserscript else { throw UserscriptPackError.notUserscript(entry.port?.compat ?? "") }
        let scripts = ((try? fm.contentsOfDirectory(atPath: stage.path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".user.js") }.sorted()
        guard scripts.count == 1, let file = scripts.first else { throw UserscriptPackError.scriptCount(scripts.count) }
        let scriptData = try Data(contentsOf: stage.appendingPathComponent(file))
        guard let source = String(data: scriptData, encoding: .utf8), let meta = UserscriptMetadata.parse(source) else {
            throw UserscriptPackError.noMetadata(file)
        }
        guard let version = meta.first("version"), !version.isEmpty else { throw UserscriptPackError.noVersion(file) }

        // 1. Fetch and pin. Never trust copies committed to the source.
        let (files, unpinned) = try fetchFiles(meta, into: stage, pins: port.pins, options: options, fetch: fetch)

        // 2. The market record: `name` = id means the script's own `@name`.
        try PortRecord(entry, port, version: version).write(to: stage)

        // 3. What the app will make of it.
        let manifest: PluginManifest
        do {
            manifest = try PluginManifest.load(from: stage)
        } catch {
            throw UserscriptPackError.notLoadable(String(describing: error))
        }
        guard manifest.type == .script, let info = manifest.userscript else {
            throw UserscriptPackError.notLoadable("the app does not read it as a userscript")
        }
        if let missing = manifest.unsupported?.first(where: { $0.hasPrefix("@require ") || $0.hasPrefix("@resource ") }) {
            throw UserscriptPackError.notLoadable("\(missing) is not in the bundle")
        }

        // 4. The report.
        let review = Review(entry: entry, meta: meta, info: info, manifest: manifest, script: file, scriptData: scriptData,
                            source: source, files: files, unpinned: unpinned)
        let (warnings, report) = review.write()
        return Result(manifest: manifest, script: file, files: files, warnings: warnings, report: report)
    }

    /// Fetches a script's `@require`, `@resource` and `@icon` into `stage`, where the app looks
    /// (`UserscriptConversion.requireFile` / `resourceFile`), after deleting copies already there;
    /// checks each against the hashes in its URL (subresource integrity) and `pins`. The market's
    /// packing and the full build's side-loading (`UserscriptSideload`) both use it.
    public static func fetchFiles(_ meta: UserscriptMetadata, into stage: URL, pins: [String: String]?,
                                  options: Options, fetch: Fetch) throws -> (files: [File], unpinned: [String: String]) {
        let fm = FileManager.default
        for folder in ["require", "resource"] {
            let url = stage.appendingPathComponent(folder)
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        }
        var wanted: [(kind: String, url: String, path: String, limit: Int)] = []
        for url in meta.values("require") where !wanted.contains(where: { $0.url == url && $0.kind == "@require" }) {
            wanted.append(("@require", url, UserscriptConversion.requireFile(for: url), options.maxRequireBytes))
        }
        for line in meta.values("resource") {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let url = parts[1].trimmingCharacters(in: .whitespaces)
            wanted.append(("@resource " + parts[0], url, UserscriptConversion.resourceFile(for: url), options.maxResourceTotal))
        }
        // The icon is only shown by the app: it needs no pin, and a missing one does not stop the build.
        if let url = UserscriptConversion.iconURL(meta), !wanted.contains(where: { $0.url == url }) {
            wanted.append(("@icon", url, UserscriptConversion.resourceFile(for: url), Self.maxIconBytes))
        }
        var files: [File] = []
        var fetched: [String: Data] = [:]
        var unpinned: [String: String] = [:]
        for item in wanted {
            let data: Data
            if let done = fetched[item.url] {
                data = done
            } else if item.kind == "@icon" {
                guard let icon = try? Self.icon(item.url, limit: item.limit, fetch: fetch) else { continue }
                data = icon
                fetched[item.url] = data
            } else {
                guard let target = fetchURL(item.url) else { throw UserscriptPackError.badURL(item.url) }
                data = try fetch(target, item.limit)
                guard data.count <= item.limit else { throw UserscriptPackError.tooLarge(url: item.url, limit: item.limit) }
                fetched[item.url] = data
            }
            let sha = Digest.sha256Hex(data)
            var pin = Pin.none
            let hashes = integrity(of: item.url)
            for hash in hashes {
                guard digest(data, hash.algorithm) == hash.digest else {
                    throw UserscriptPackError.integrityMismatch(url: item.url, algorithm: hash.algorithm)
                }
            }
            if !hashes.isEmpty { pin = .integrity }
            if let expected = pins?[item.url] {
                guard expected == sha else { throw UserscriptPackError.pinMismatch(url: item.url, expected: expected, actual: sha) }
                if pin == .none { pin = .registry }
            }
            if pin == .none, item.kind != "@icon" { unpinned[item.url] = sha }
            let text = String(data: data, encoding: .utf8)
            files.append(File(kind: item.kind, url: item.url, path: item.path, size: data.count, sha256: sha, pin: pin,
                              hints: item.kind == "@require" ? codeHints(text ?? "") : []))
        }
        if !unpinned.isEmpty, !options.allowUnpinned { throw UserscriptPackError.unpinned(unpinned) }
        var requireTotal = 0, resourceTotal = 0
        for (url, data) in fetched {
            if files.contains(where: { $0.url == url && $0.kind == "@require" }) { requireTotal += data.count }
            if files.contains(where: { $0.url == url && $0.kind.hasPrefix("@resource") }) { resourceTotal += data.count }
        }
        guard requireTotal <= options.maxRequireTotal else {
            throw UserscriptPackError.tooLarge(url: "@require (all)", limit: options.maxRequireTotal)
        }
        guard resourceTotal <= options.maxResourceTotal else {
            throw UserscriptPackError.tooLarge(url: "@resource (all)", limit: options.maxResourceTotal)
        }
        for file in files {
            let target = stage.appendingPathComponent(file.path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fetched[file.url]!.write(to: target, options: .atomic)
        }
        return (files, unpinned)
    }

    /// The largest icon the market keeps.
    static let maxIconBytes = 512 << 10

    /// An `@icon`: an http(s) URL, or a `data:` URL (often base64) written in the script.
    static func icon(_ url: String, limit: Int, fetch: Fetch) throws -> Data {
        if url.lowercased().hasPrefix("data:") {
            guard let comma = url.firstIndex(of: ",") else { throw UserscriptPackError.badURL(url) }
            let header = url[..<comma].lowercased(), body = String(url[url.index(after: comma)...])
            let data = header.hasSuffix(";base64") ? Data(base64Encoded: body.removingPercentEncoding ?? body)
                : body.removingPercentEncoding.map { Data($0.utf8) }
            guard let data, data.count <= limit else { throw UserscriptPackError.badURL(String(url.prefix(40))) }
            return data
        }
        guard let target = fetchURL(url) else { throw UserscriptPackError.badURL(url) }
        let data = try fetch(target, limit)
        guard data.count <= limit else { throw UserscriptPackError.tooLarge(url: url, limit: limit) }
        return data
    }

    // MARK: Hashes

    /// The URL to download: the script's URL without its fragment (which holds the hashes).
    static func fetchURL(_ raw: String) -> URL? {
        guard var components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              components.host?.isEmpty == false else { return nil }
        components.fragment = nil
        return components.url
    }

    /// Hashes in a URL's fragment: `#sha256=<hex or base64>` or `#sha256-<base64>`, several separated
    /// by commas. md5 and sha1 are left out: too weak to vouch for code.
    static func integrity(of url: String) -> [(algorithm: String, digest: Data)] {
        guard let mark = url.firstIndex(of: "#") else { return [] }
        let lengths = ["sha256": 32, "sha384": 48, "sha512": 64]
        var hashes: [(algorithm: String, digest: Data)] = []
        for item in url[url.index(after: mark)...].split(separator: ",") {
            let text = item.trimmingCharacters(in: .whitespaces)
            guard let separator = text.firstIndex(where: { $0 == "=" || $0 == "-" }) else { continue }
            let algorithm = text[..<separator].lowercased()
            guard let length = lengths[algorithm],
                  let value = decodeDigest(String(text[text.index(after: separator)...]), length: length) else { continue }
            hashes.append((algorithm, value))
        }
        return hashes
    }

    static func decodeDigest(_ text: String, length: Int) -> Data? {
        if text.count == length * 2, text.allSatisfy(\.isHexDigit) {
            var bytes: [UInt8] = []
            var index = text.startIndex
            while index < text.endIndex {
                let next = text.index(index, offsetBy: 2)
                guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
                bytes.append(byte)
                index = next
            }
            return Data(bytes)
        }
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64), data.count == length else { return nil }
        return data
    }

    static func digest(_ data: Data, _ algorithm: String) -> Data {
        switch algorithm {
        case "sha384": return Data(SHA384.hash(data: data))
        case "sha512": return Data(SHA512.hash(data: data))
        default: return Data(SHA256.hash(data: data))
        }
    }

    // MARK: Hints for reviewers

    /// Signs that code is minified or obfuscated. Minified libraries are normal in `@require`; the
    /// reviewer then checks that the file is the library's official build.
    static func codeHints(_ text: String) -> [String] {
        func count(_ pattern: String) -> Int {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return 0 }
            return re.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        }
        var hints: [String] = []
        let longest = text.split(separator: "\n", omittingEmptySubsequences: false).map(\.utf8.count).max() ?? 0
        if longest > 1000 { hints.append("the longest line has \(longest) characters: minified code") }
        if count(#"eval\s*\(\s*function\s*\(\s*p\s*,\s*a\s*,\s*c\s*,\s*k\s*,\s*e"#) > 0 {
            hints.append("obfuscated with packer (`eval(function(p,a,c,k,e...`)")
        }
        let hexNames = count(#"\b_0x[0-9a-fA-F]{4,}\b"#)
        if hexNames >= 20 { hints.append("names like those of javascript-obfuscator, `_0x...` (\(hexNames) times)") }
        let evals = count(#"\beval\s*\("#)
        if evals > 0 { hints.append("`eval(` \(evals) times") }
        let functions = count(#"\bnew\s+Function\s*\("#)
        if functions > 0 { hints.append("`new Function(` \(functions) times") }
        let decoded = count(#"\batob\s*\("#)
        if decoded > 0 { hints.append("`atob(` \(decoded) times: strings decoded only while running") }
        let escapes = count(#"\\x[0-9a-fA-F]{2}"#)
        if escapes > 200 { hints.append("`\\x..` escapes \(escapes) times") }
        let charCodes = count(#"fromCharCode"#)
        if charCodes > 10 { hints.append("`fromCharCode` \(charCodes) times") }
        return hints
    }

    /// A rule that covers every site: `*://*/*`, `<all_urls>`, `*`, `http*://*`, `*://*.*/*`.
    static func coversEverySite(_ rule: String) -> Bool {
        let rule = rule.trimmingCharacters(in: .whitespaces)
        if rule == "<all_urls>" || rule.allSatisfy({ $0 == "*" }) { return true }
        if rule.hasPrefix("/") { return false } // a regular expression: the report quotes it for a person to read
        guard let range = rule.range(of: "://") else { return rule.hasPrefix("*") }
        let host = rule[range.upperBound...].prefix { $0 != "/" }
        return host.allSatisfy { $0 == "*" || $0 == "." }
    }
}

public enum UserscriptPackError: Error, LocalizedError, Equatable {
    case notUserscript(String)
    case scriptCount(Int)
    case noMetadata(String)
    case noVersion(String)
    case badURL(String)
    case tooLarge(url: String, limit: Int)
    case integrityMismatch(url: String, algorithm: String)
    case pinMismatch(url: String, expected: String, actual: String)
    /// URL -> sha256 of what was fetched.
    case unpinned([String: String])
    case notLoadable(String)

    public var errorDescription: String? {
        switch self {
        case .notUserscript(let compat):
            return "compat is \"\(compat)\"; only \"\(UserscriptConversion.compat)\" entries are userscripts."
        case .scriptCount(let count):
            return "The bundle must hold exactly one .user.js file at its root (found \(count))."
        case .noMetadata(let file): return "\(file) has no // ==UserScript== block."
        case .noVersion(let file): return "\(file) has no @version."
        case .badURL(let url): return "\(url) is not an http(s) URL."
        case .tooLarge(let url, let limit): return "\(url) is larger than \(limit) bytes."
        case .integrityMismatch(let url, let algorithm):
            return "\(url): the file does not match the \(algorithm) written in its URL."
        case .pinMismatch(let url, let expected, let actual):
            return "\(url): sha256 is \(actual), but the registry pins \(expected). The file changed since it was reviewed."
        case .unpinned(let files):
            let lines = files.keys.sorted().map { "    \"\($0)\": \"\(files[$0]!)\"" }.joined(separator: ",\n")
            return "These @require/@resource files are pinned neither by a #sha256= in their URL nor by the entry's "
                + "\"pins\", so they could change after review. Review them, then add to the registry entry:\n"
                + "  \"pins\": {\n\(lines)\n  }"
        case .notLoadable(let reason): return "The app could not load the bundle: \(reason)"
        }
    }
}
