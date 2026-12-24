import DMCore
import Foundation

/// The review report for a userscript bundle (`UserscriptPacker`): what the script asks for, what the
/// app will let it do, and what a reviewer should look at. Markdown in Traditional Chinese, for the
/// registry's PR comment. Everything from the script is untrusted: it only appears inside code spans.
struct Review {
    var entry: RegistryEntry
    var meta: UserscriptMetadata
    var info: UserscriptCompat
    var manifest: PluginManifest
    var script: String
    var scriptData: Data
    var source: String
    var files: [UserscriptPacker.File]
    var unpinned: [String: String]

    /// The first line, `<!-- userscript-warnings: N -->`, lets CI read the count.
    func write() -> (warnings: [String], report: String) {
        let area = manifest.operation
        let rule = area?.scripts?.first
        let permissions = area?.permissions
        let grants = info.grants
        let pageWorld = permissions?.web?.script == "page"
        let network = permissions?.network ?? []
        var warnings: [String] = []

        // Who may use it
        if (info.license ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            warnings.append("No `@license`: the store distributes the script again, so its author has to agree before it can be listed.")
        }
        // Where it runs
        // As the script wrote them: the app reads `@match` the way Tampermonkey does (`UserscriptMatch`).
        var rules: [String] = []
        for key in ["match", "include", "exclude", "exclude-match"] {
            for value in meta.values(key) {
                rules.append("`@\(key)` " + code(value))
                guard key == "match" || key == "include" else { continue }
                if UserscriptPacker.coversEverySite(value) {
                    warnings.append("Runs on every site (`@\(key)` \(code(value))): ask the author to narrow it down or to say why.")
                } else if key == "include", value.hasPrefix("/") {
                    warnings.append("`@include` is a regular expression; check what it matches: \(code(value))")
                }
            }
        }
        if (rule?.matches ?? []).isEmpty, (rule?.includes ?? []).isEmpty {
            warnings.append("No `@match` or `@include`: the script runs on no page.")
        }
        // What it asks the app for
        let unsupported = manifest.unsupported ?? []
        if !unsupported.isEmpty {
            warnings.append("Not supported: \(unsupported.map(code).joined(separator: ", ")). It installs, and fails where it uses them (the plug-in's settings page lists them too).")
        }
        let requests = grants.contains { UserscriptConversion.requestGrants.contains($0) }
        let bridged = grants.filter { UserscriptConversion.bridgedGrants.contains($0) }
        if pageWorld, !bridged.isEmpty {
            warnings.append("Runs in the page's world and uses functions of the app (\(bridged.map(code).joined(separator: ", "))): "
                + "the page can change the built-in objects, and the script may hand `GM_*` to the page. See whether it puts `GM_*` or what it fetched on `unsafeWindow`.")
        }
        // Network
        let connects = info.connects.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if requests, connects.isEmpty {
            warnings.append("Uses `GM_xmlhttpRequest` without `@connect`: it reaches only the site of the page, unless the entry's `permissions.network` allows more.")
        }
        if connects.contains("*") { warnings.append("`@connect *`: asks for every site.") }
        if network.contains(where: { $0.raw == "*" }) {
            warnings.append("The entry's `permissions.network` has `*`: it can reach every site, with the cookies of the browser it runs in.")
        }
        for host in connects where host != "*" && host.lowercased() != "self" {
            let bare = host.hasPrefix("*.") ? String(host.dropFirst(2)) : host
            if requests, !network.contains(where: { $0.matches(host: bare.lowercased()) }) {
                warnings.append("`@connect` \(code(host)) is not in the entry's `permissions.network`: it cannot be reached. Add it if the script needs it.")
            }
        }
        let declared = UserscriptConversion.connectPatterns(connects)
        for pattern in network where pattern.raw != "*" {
            let host = pattern.raw.hasPrefix("*.") ? String(pattern.raw.dropFirst(2)) : pattern.raw
            if !declared.contains(where: { $0.matches(host: host) }) {
                warnings.append("The entry allows a site the script does not name in `@connect`: \(code(pattern.raw)).")
            }
        }
        // Files
        for file in files {
            if file.url.lowercased().hasPrefix("http:") {
                // `@...` outside a code span would mention a GitHub user.
                warnings.append("`\(file.kind.split(separator: " ").first.map(String.init) ?? "")` \(code(file.url)) is http, not https.")
            }
            if !file.hints.isEmpty {
                warnings.append("`@require` \(code(file.url)) is minified or obfuscated: make sure it is an official version of the library (compare it with the published file).")
            }
        }
        if !unpinned.isEmpty {
            warnings.append("`@require` / `@resource` files without a pinned hash: \(unpinned.count). After the review add `pins` to the entry (see below), or publishing fails.")
        }
        let scriptHints = UserscriptPacker.codeHints(source)
        if !scriptHints.isEmpty {
            warnings.append("The script itself looks minified or obfuscated (code nobody can read is not accepted): \(scriptHints.joined(separator: "; ")).")
        }
        for antifeature in info.antifeatures ?? [] {
            warnings.append("The script names an `@antifeature` itself: \(code(antifeature)) (ads, tracking, mining and the like). The install window shows it; make sure it is true.")
        }
        if let icon = info.icon, !files.contains(where: { $0.kind == "@icon" }) {
            warnings.append("`@icon` could not be fetched or is too big; the app uses its default icon: \(code(String(icon.prefix(120))))")
        }

        // Write it
        var md: [String] = ["<!-- userscript-warnings: \(warnings.count) -->"]
        md.append("#### Userscript \(code(info.name)) \(code(info.version ?? "?"))")
        md.append("")
        md.append("- File: \(code(script)), \(scriptData.count) bytes, sha256 `\(Digest.sha256Hex(scriptData))`")
        if let namespace = info.namespace { md.append("- `@namespace`: \(code(namespace))") }
        if let author = info.author { md.append("- `@author`: \(code(author))") }
        md.append("- `@license`: " + (info.license.map(code) ?? "**missing**"))
        if let description = info.description { md.append("- `@description`: \(code(description))") }
        let runAt = info.runAt ?? "document-idle"
        md.append("- Runs: `@run-at` \(code(runAt)) (becomes `\(rule?.runAt ?? "end")`); "
                  + (rule?.frames == "main" ? "only in the main frame (`@noframes`)" : "in iframes too"))
        md.append("- World: " + (pageWorld ? "the page's (`unsafeWindow` is the page's `window`)" : "the script's own (it does not see the page's variables)")
                  + (info.sandbox.map { "; `@sandbox` \(code($0))" } ?? ""))
        if info.unwrap == true { md.append("- `@unwrap`: put into the page as it is, without `GM_*`; its top-level variables become the page's globals.") }
        if let tags = info.tags { md.append("- `@tag`: " + tags.map(code).joined(separator: ", ")) }
        if let support = info.supportURL { md.append("- `@supportURL`: \(code(support))") }
        if let copyright = info.copyright { md.append("- `@copyright`: \(code(copyright))") }
        md.append("- Goes through the app: " + (bridged.isEmpty ? "no" : "yes (`GM_*` use the app's channel)"))
        md.append("")
        if warnings.isEmpty {
            md.append("**Look at**: nothing.")
        } else {
            md.append("**Look at (\(warnings.count))**")
            md.append("")
            for (index, warning) in warnings.enumerated() { md.append("\(index + 1). \(warning)") }
        }
        md.append("")
        md.append("**Where it runs**")
        md.append("")
        md.append(contentsOf: (rules.isEmpty ? ["(none)"] : rules).map { "- " + $0 })
        md.append("")
        md.append("**`@grant`**")
        md.append("")
        let groups: [(String, Set<String>)] = [
            ("Without the app", UserscriptConversion.builtinGrants.union(["unsafeWindow"])),
            ("Values (kept in the app, separately for each script)", UserscriptConversion.storageGrants),
            ("Connections (only to the sites under \"Can reach\" below and the current page's, with the browser's cookies)", UserscriptConversion.requestGrants),
            ("Downloads (makes download tasks in Indium)", UserscriptConversion.downloadGrants),
            ("Tabs", UserscriptConversion.tabGrants),
            ("Userscripts menu", UserscriptConversion.menuGrants),
            ("Notifications", UserscriptConversion.notificationGrants),
            ("Clipboard (write only)", UserscriptConversion.clipboardGrants),
            ("Tab data (gone when the tab closes)", UserscriptConversion.tabDataGrants),
            ("Cookies (of the sites it runs on; not of logins the app keeps)", UserscriptConversion.cookieGrants),
            ("Sound of the tab (mute, whether it plays)", UserscriptConversion.audioGrants),
            ("Its own tab (close, switch to it, address changes)", UserscriptConversion.windowGrants),
        ]
        var listed = false
        for (title, set) in groups {
            let used = grants.filter(set.contains)
            guard !used.isEmpty else { continue }
            md.append("- \(title): \(used.map(code).joined(separator: ", "))")
            listed = true
        }
        let other = grants.filter { grant in !groups.contains { $0.1.contains(grant) } }
        if !other.isEmpty { md.append("- Not supported: \(other.map(code).joined(separator: ", "))"); listed = true }
        if !listed { md.append("- (none)") }
        if !meta.has("grant") { md.append("- The script has no `@grant`; these are the `GM_*` found in its code (Tampermonkey does the same).") }
        md.append("")
        md.append("**Network**")
        md.append("")
        md.append("- The script's `@connect`: " + (connects.isEmpty ? "missing" : connects.map(code).joined(separator: ", ")))
        md.append("- The entry's `permissions.network`: " + (entryNetwork.map { $0.isEmpty ? "(empty)" : $0.map(code).joined(separator: ", ") } ?? "missing"))
        md.append("- Can reach: " + ((network.map { code($0.raw) }) + ["the current page's site"]).joined(separator: ", "))
        md.append("")
        if !files.isEmpty {
            md.append("**`@require` / `@resource` / `@icon`** (fetched when publishing and put into the bundle; the app never fetches them)")
            md.append("")
            for file in files {
                let pin: String
                switch file.pin {
                case .integrity: pin = "the hash in the address"
                case .registry: pin = "the entry's `pins`"
                case .none: pin = file.kind == "@icon" ? "not needed (only shown)" : "**not pinned**"
                }
                md.append("- `\(file.kind.split(separator: " ").first ?? "")`" + (file.kind.contains(" ") ? " \(code(String(file.kind.split(separator: " ", maxSplits: 1)[1])))" : "") + " \(code(file.url))")
                md.append("  - `\(file.path)`, \(file.size) bytes, sha256 `\(file.sha256)`; pinned by: \(pin)")
                if !file.hints.isEmpty { md.append("  - Code: \(file.hints.joined(separator: "; "))") }
            }
            md.append("")
        }
        if !unpinned.isEmpty {
            md.append("After reviewing these files, add this to the entry. If a file has changed when publishing later, the build fails:")
            md.append("")
            md.append("```json")
            md.append("\"pins\": {")
            md.append(unpinned.keys.sorted().map { "  \(jsonString($0)): \"\(unpinned[$0]!)\"" }.joined(separator: ",\n"))
            md.append("}")
            md.append("```")
            md.append("")
        }
        md.append("**Code (\(code(script)))**: " + (scriptHints.isEmpty ? "no sign of minified or obfuscated code." : scriptHints.joined(separator: "; ")))
        md.append("")
        md.append("<details><summary>metadata block</summary>")
        md.append("")
        md.append("```")
        md.append(String(info.metaBlock.prefix(4000)).replacingOccurrences(of: "```", with: "'''"))
        md.append("```")
        md.append("</details>")
        return (warnings, md.joined(separator: "\n") + "\n")
    }

    /// `permissions.network` as the registry entry wrote it (nil when missing).
    var entryNetwork: [String]? {
        guard case .object(let object)? = entry.port?.permissions, let value = object["network"] else { return nil }
        guard case .array(let items) = value else { return [] }
        return items.compactMap { if case .string(let text) = $0 { return text } else { return nil } }
    }

    /// Untrusted text as one inline code span: no backticks, no line breaks, at most 200 characters.
    func code(_ text: String) -> String {
        var clean = text.replacingOccurrences(of: "`", with: "'")
            .components(separatedBy: .newlines).joined(separator: " ")
        if clean.count > 200 { clean = String(clean.prefix(200)) + "..." }
        return "`" + clean + "`"
    }

    func jsonString(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = (try? encoder.encode(text)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
