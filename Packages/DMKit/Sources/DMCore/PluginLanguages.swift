import Foundation

/// Language tags (BCP 47: "en", "zh-Hant", "pt-BR") and which of a plugin's languages a user gets
/// (plan section 4, languages). Any language may be used; only the form of the tag is checked.
public enum LanguageTag {
    public static func isValid(_ tag: String) -> Bool {
        let parts = tag.split(separator: "-", omittingEmptySubsequences: false)
        guard let first = parts.first, (2...8).contains(first.count), first.allSatisfy({ $0.isASCII && $0.isLetter }), tag.count <= 35 else { return false }
        return parts.dropFirst().allSatisfy { (1...8).contains($0.count) && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }
    }

    struct Parts: Equatable {
        var language: String
        var script: String?
        var region: String?

        init(_ tag: String) {
            var parts = tag.replacingOccurrences(of: "_", with: "-").lowercased().split(separator: "-").map(String.init)
            let first = parts.isEmpty ? "" : parts.removeFirst()
            language = ["iw": "he", "in": "id", "no": "nb", "tl": "fil"][first] ?? first
            for part in parts {
                if part.count == 1 { break } // extensions and private use say nothing about the texts
                if part.count == 4, script == nil, region == nil, part.allSatisfy(\.isLetter) { script = part }
                else if region == nil, part.count == 2 || (part.count == 3 && part.allSatisfy(\.isNumber)) { region = part }
            }
            // Chinese is the one where the region tells which script, and the scripts are not read alike.
            if language == "zh", script == nil { script = ["tw", "hk", "mo"].contains(region ?? "") ? "hant" : "hans" }
        }
    }

    /// The one of `available` for someone who reads `preferred`, best first. For each: the very same,
    /// then the same language and script, then the same language. Nil when there is none.
    public static func best(for preferred: [String], among available: [String]) -> String? {
        let known = available.sorted().map { (tag: $0, parts: Parts($0)) }
        for wanted in preferred.map(Parts.init) {
            let same = known.filter { $0.parts.language == wanted.language }
            if let exact = same.first(where: { $0.parts == wanted }) { return exact.tag }
            let script = same.filter { $0.parts.script == wanted.script }
            // "pt" before "pt-BR" for someone who reads "pt-PT".
            if let close = script.first(where: { $0.parts.region == nil }) ?? script.first
                ?? same.first(where: { $0.parts.region == nil }) ?? same.first { return close.tag }
        }
        return nil
    }

    /// Which texts a plugin (or its entry in a directory) shows. `source`: the language it was written in,
    /// nil when nobody said. `fallback`: what the author marked as the default.
    /// - Returns: one of `translated`, or nil for the source text.
    public static func choose(for preferred: [String], source: String?, fallback: String?, translated: [String]) -> String? {
        let all = translated + (source.map { [$0] } ?? [])
        func pick(_ languages: [String]) -> String?? {
            guard let best = best(for: languages, among: all) else { return nil }
            return .some(translated.contains(best) && best != source ? best : nil)
        }
        if let found = pick(preferred) { return found }
        if let fallback { return pick([fallback]) ?? nil }
        // The source text of an unknown language may well be the user's own.
        return source == nil ? nil : pick(["en"]) ?? nil
    }
}

/// `locales/<language>.json`: a plugin's texts in one more language. Only texts: fields are found by the
/// `name` or `id` they have anyway, and what is missing here stays as `plugin.json` says it.
public struct PluginTexts: Codable, Hashable, Sendable {
    public struct Field: Codable, Hashable, Sendable {
        public var title: String?
        public var description: String?
        /// By the option's value.
        public var options: [String: String]?

        public init(title: String? = nil, description: String? = nil, options: [String: String]? = nil) {
            self.title = title
            self.description = description
            self.options = options
        }
    }

    public struct Browser: Codable, Hashable, Sendable {
        public var title: String?
        /// By the button's id.
        public var toolbar: [String: String]?

        public init(title: String? = nil, toolbar: [String: String]? = nil) {
            self.title = title
            self.toolbar = toolbar
        }
    }

    public var name: String?
    public var summary: String?
    /// The long text on the directory's website.
    public var description: String?
    public var settings: [String: Field]?
    public var newTask: [String: Field]?
    public var taskOptions: [String: Field]?
    public var taskInfo: [String: Field]?
    /// Titles, by id.
    public var accounts: [String: String]?
    public var pages: [String: String]?
    public var browser: Browser?
    public var linkMenu: [String: String]?
    /// What the plugin's own programs and pages show, by the text in the code. The app only hands them on
    /// (`indium.texts`).
    public var texts: [String: String]?

    public init(name: String? = nil, summary: String? = nil, settings: [String: Field]? = nil) {
        self.name = name
        self.summary = summary
        self.settings = settings
    }

    static let folder = "locales"

    /// Every `locales/<language>.json` of a plugin folder.
    static func read(from directory: URL) throws -> [String: PluginTexts]? {
        let folder = directory.appendingPathComponent(Self.folder, isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        var found: [String: PluginTexts] = [:]
        for name in names.sorted() where name.hasSuffix(".json") && !name.hasPrefix(".") {
            found[String(name.dropLast(5))] = try read(Data(contentsOf: folder.appendingPathComponent(name)), name: name)
        }
        return found.isEmpty ? nil : found
    }

    /// The same from an archive's files.
    public static func read(files: [(path: String, data: Data)]) throws -> [String: PluginTexts]? {
        var found: [String: PluginTexts] = [:]
        for file in files where file.path.hasPrefix(folder + "/") && file.path.hasSuffix(".json") {
            let name = String(file.path.dropFirst(folder.count + 1))
            guard !name.contains("/"), !name.hasPrefix(".") else { continue }
            found[String(name.dropLast(5))] = try read(file.data, name: name)
        }
        return found.isEmpty ? nil : found
    }

    private static func read(_ data: Data, name: String) throws -> PluginTexts {
        guard LanguageTag.isValid(String(name.dropLast(5))) else {
            throw UserFacingError(L("The file name of locales/\(name) isn't a language code (for example en.json, zh-Hant.json)"))
        }
        do {
            return try JSONDecoder().decode(PluginTexts.self, from: data)
        } catch {
            throw UserFacingError(L("locales/\(name) can't be read: \(error)"))
        }
    }
}

extension PluginManifest {
    /// The plugin as this user reads it: every text the app draws, in one of the plugin's languages.
    /// Nothing but texts changes. `textLanguage` says which one it became.
    public func localized(for preferred: [String] = Locale.preferredLanguages) -> PluginManifest {
        var manifest = self
        let chosen = LanguageTag.choose(for: preferred, source: language, fallback: defaultLanguage,
                                        translated: (locales ?? [:]).keys.sorted())
        manifest.textLanguage = chosen ?? language
        guard let chosen, let texts = locales?[chosen] else { return manifest }
        // The original stays findable (`allNames`).
        if let language, locales?[language] == nil { manifest.locales?[language] = PluginTexts(name: name, summary: summary) }
        func fill(_ text: inout String, _ new: String?) { if let new, !new.isEmpty { text = new } }
        func fill(_ text: inout String?, _ new: String?) { if let new, !new.isEmpty { text = new } }
        manifest.programTexts = texts.texts ?? [:]
        fill(&manifest.name, texts.name)
        fill(&manifest.summary, texts.summary)
        func fill(_ fields: inout [PluginField]?, _ new: [String: PluginTexts.Field]?) {
            guard let new, let old = fields else { return }
            fields = old.map { field in
                guard let text = new[field.name] else { return field }
                var field = field
                fill(&field.title, text.title)
                fill(&field.description, text.description)
                field.options = field.options?.map { .init(label: text.options?[$0.value.displayString] ?? $0.label, value: $0.value) }
                return field
            }
        }
        fill(&manifest.settings, texts.settings)
        fill(&manifest.taskOptions, texts.taskOptions)
        fill(&manifest.taskInfo, texts.taskInfo)
        for index in (manifest.accounts ?? []).indices {
            fill(&manifest.accounts![index].title, texts.accounts?[manifest.accounts![index].id])
        }
        func fill(_ area: inout PluginArea?) {
            guard var filled = area else { return }
            fill(&filled.newTask, texts.newTask)
            for index in (filled.pages ?? []).indices { fill(&filled.pages![index].title, texts.pages?[filled.pages![index].id]) }
            if filled.browser != nil {
                fill(&filled.browser!.title, texts.browser?.title)
                for index in (filled.browser!.toolbar ?? []).indices {
                    fill(&filled.browser!.toolbar![index].title, texts.browser?.toolbar?[filled.browser!.toolbar![index].id])
                }
            }
            for index in (filled.permissions.web?.linkMenu ?? []).indices {
                fill(&filled.permissions.web!.linkMenu![index].title, texts.linkMenu?[filled.permissions.web!.linkMenu![index].id])
            }
            area = filled
        }
        fill(&manifest.operation)
        fill(&manifest.engine)
        fill(&manifest.runtime)
        return manifest
    }

    /// The name and summary in every language, for the search.
    public var allNames: [String] {
        [name, summary].compactMap { $0 } + (locales ?? [:]).values.flatMap { [$0.name, $0.summary].compactMap { $0 } }
    }

    /// Translations of things `plugin.json` does not have: mostly a misspelt name. For the author and the reviewer.
    public var unusedTexts: [String] {
        var unused: [String] = []
        func check(_ language: String, _ place: String, _ given: [String]?, _ known: [String]) {
            unused += (given ?? []).filter { !known.contains($0) }.sorted().map { "locales/\(language).json: \(place).\($0)" }
        }
        let areas = [operation, engine, runtime].compactMap { $0 }
        for (language, texts) in (locales ?? [:]).sorted(by: { $0.key < $1.key }) {
            let places: [(String, [String: PluginTexts.Field]?, [PluginField]?)] = [
                ("settings", texts.settings, settings), ("newTask", texts.newTask, taskArea?.newTask),
                ("taskOptions", texts.taskOptions, taskOptions), ("taskInfo", texts.taskInfo, taskInfo),
            ]
            for (place, given, fields) in places {
                check(language, place, given.map { Array($0.keys) }, (fields ?? []).map(\.name))
                for field in fields ?? [] {
                    check(language, "\(place).\(field.name).options", given?[field.name]?.options.map { Array($0.keys) },
                          (field.options ?? []).map(\.value.displayString))
                }
            }
            check(language, "accounts", texts.accounts.map { Array($0.keys) }, (accounts ?? []).map(\.id))
            check(language, "pages", texts.pages.map { Array($0.keys) }, areas.flatMap { $0.pages ?? [] }.map(\.id))
            check(language, "browser.toolbar", texts.browser?.toolbar.map { Array($0.keys) }, areas.flatMap { $0.browser?.toolbar ?? [] }.map(\.id))
            check(language, "linkMenu", texts.linkMenu.map { Array($0.keys) }, areas.flatMap { $0.permissions.web?.linkMenu ?? [] }.map(\.id))
        }
        return unused
    }

    /// The tags in `plugin.json` must be language tags; so must the names under `locales` in a port's record.
    public func checkLanguages() throws {
        for tag in [language, defaultLanguage].compactMap({ $0 }) + (locales ?? [:]).keys where !LanguageTag.isValid(tag) {
            throw UserFacingError(L("\"\(tag)\" isn't a language code (for example en, zh-Hant)"))
        }
        if let defaultLanguage, LanguageTag.best(for: [defaultLanguage], among: (locales ?? [:]).keys + [language].compactMap { $0 }) == nil {
            throw UserFacingError(L("defaultLanguage is \"\(defaultLanguage)\", but there are no texts in that language"))
        }
    }
}
