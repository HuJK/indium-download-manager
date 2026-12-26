import XCTest
@testable import DMCore
import DMTestSupport

final class PluginLanguagesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("languages-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func plugin(_ files: [String: String]) throws -> URL {
        let folder = root.appendingPathComponent(UUID().uuidString)
        for (path, text) in files {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        return folder
    }

    func testAnyLanguageTagIsTaken() {
        for tag in ["en", "zh-Hant", "zh-Hant-TW", "pt-BR", "tlh", "nan-Hant-TW", "sr-Latn-RS", "es-419", "de-1996"] {
            XCTAssertTrue(LanguageTag.isValid(tag), tag)
        }
        for tag in ["", "e", "zh_TW", "en-", "-en", "\u{82F1}\u{6587}", "en us", "../en", "index.backup"] { XCTAssertFalse(LanguageTag.isValid(tag), tag) }
    }

    func testTheClosestLanguage() {
        func best(_ preferred: [String], _ available: [String]) -> String? { LanguageTag.best(for: preferred, among: available) }
        XCTAssertEqual(best(["zh-Hant-TW"], ["en", "zh-Hans", "zh-Hant"]), "zh-Hant")
        XCTAssertEqual(best(["zh-Hant-TW"], ["zh-TW", "zh-Hant", "zh-HK"]), "zh-TW", "the very same, however it is written")
        XCTAssertEqual(best(["zh-Hant-TW"], ["zh-CN", "zh-HK"]), "zh-HK", "the script before anything")
        XCTAssertEqual(best(["zh-Hant-TW", "en-US"], ["zh-CN", "en"]), "zh-CN", "the other script before the next language")
        XCTAssertEqual(best(["zh-Hans-CN"], ["zh", "zh-TW"]), "zh")
        XCTAssertEqual(best(["en-GB"], ["en-AU", "en", "en-US"]), "en")
        XCTAssertEqual(best(["pt-PT"], ["pt-BR"]), "pt-BR")
        XCTAssertEqual(best(["fr-FR", "ja-JP"], ["en", "ja"]), "ja", "the user's order counts, not the plugin's")
        XCTAssertEqual(best(["he-IL"], ["iw"]), "iw")
        XCTAssertNil(best(["fr"], ["en", "ja"]))
        XCTAssertNil(best([], ["en"]))
    }

    func testWhatIsShownWhenNothingFits() {
        func choose(_ preferred: [String], source: String?, fallback: String? = nil, _ translated: [String]) -> String? {
            LanguageTag.choose(for: preferred, source: source, fallback: fallback, translated: translated)
        }
        // nil: as plugin.json has it.
        XCTAssertNil(choose(["zh-Hant-TW"], source: "zh-Hant", ["en", "ja"]), "the original is one of the languages")
        XCTAssertEqual(choose(["fr"], source: "zh-Hant", ["en", "ja"]), "en")
        XCTAssertEqual(choose(["fr"], source: "zh-Hant", fallback: "ja", ["en", "ja"]), "ja", "the author's mark comes before English")
        XCTAssertNil(choose(["fr"], source: "zh-Hant", fallback: "zh-Hant", ["en"]), "the original may be the default")
        XCTAssertNil(choose(["fr"], source: "de", ["ja"]))
        // Nobody said what the original is in: a Chinese reader must not get English for a Chinese plugin.
        XCTAssertNil(choose(["zh-Hant-TW"], source: nil, ["en"]))
        XCTAssertEqual(choose(["en-US"], source: nil, ["en"]), "en")
        XCTAssertEqual(choose(["zh-Hant-TW"], source: nil, fallback: "en", ["en"]), "en", "unless the author wants it")
        XCTAssertNil(choose(["en"], source: "en", ["ja"]))
    }

    private static let plugin = """
    { "id": "demo", "name": "\u{793A}\u{7BC4}", "version": "1", "summary": "\u{4E00}\u{884C}\u{8AAA}\u{660E}", "language": "zh-Hant",
      "type": "task",
      "operation": { "env": "js", "entry": "o.js",
        "browser": { "title": "\u{700F}\u{89BD}\u{5668}", "toolbar": [ { "id": "media", "title": "\u{5A92}\u{9AD4}" }, { "id": "other", "title": "\u{5176}\u{4ED6}" } ] },
        "permissions": { "network": ["a.test"], "web": { "navigate": ["*"], "linkMenu": ["download", { "id": "save", "title": "\u{5B58}\u{8D77}\u{4F86}" }] } } },
      "engine": { "env": "js", "entry": "e.js", "newTask": [ { "name": "n", "title": "\u{65B0}" } ] },
      "settings": [
        { "name": "quality", "title": "\u{756B}\u{8CEA}", "description": "\u{8D8A}\u{9AD8}\u{8D8A}\u{5927}", "type": "select", "value": "1080",
          "options": [ { "label": "\u{6700}\u{9AD8}", "value": "1080" }, { "label": "\u{4E00}\u{822C}", "value": 720 } ] },
        { "name": "folder", "title": "\u{8CC7}\u{6599}\u{593E}", "value": "\u{4E0B}\u{8F09}" } ],
      "taskOptions": [ { "name": "o", "title": "\u{9078}\u{9805}" } ],
      "taskInfo": [ { "name": "i", "title": "\u{8CC7}\u{8A0A}" } ],
      "accounts": [ { "id": "main", "type": "web", "title": "\u{5E33}\u{865F}" } ] }
    """
    private static let english = """
    { "name": "Demo", "summary": "One line",
      "settings": { "quality": { "title": "Quality", "options": { "1080": "Best", "720": "Normal" } } },
      "newTask": { "n": { "title": "New" } }, "taskOptions": { "o": { "title": "Option" } }, "taskInfo": { "i": { "title": "Info" } },
      "accounts": { "main": "Account" }, "browser": { "title": "Browser", "toolbar": { "media": "Media" } },
      "linkMenu": { "save": "Keep it" }, "texts": { "\\u8655\\u7406\\u4e2d": "Working" } }
    """

    func testEveryTextTheAppDrawsIsTranslated() throws {
        let folder = try plugin(["plugin.json": Self.plugin, "locales/en.json": Self.english, "locales/tlh.json": #"{ "name": "ghItlh" }"#])
        let written = try PluginManifest.load(from: folder)
        XCTAssertEqual(written.name, "\u{793A}\u{7BC4}")
        XCTAssertEqual(written.locales?.keys.sorted(), ["en", "tlh"])
        XCTAssertEqual(written.unusedTexts, [])

        let english = written.localized(for: ["en-US", "zh-Hant-TW"])
        XCTAssertEqual([english.name, english.summary, english.textLanguage], ["Demo", "One line", "en"])
        let quality = try XCTUnwrap(english.settings?.first)
        XCTAssertEqual([quality.title, quality.description], ["Quality", "\u{8D8A}\u{9AD8}\u{8D8A}\u{5927}"], "what is not translated stays")
        XCTAssertEqual(quality.options?.map(\.label), ["Best", "Normal"])
        XCTAssertEqual(quality.options?.map(\.value), [.string("1080"), .number(720)])
        XCTAssertEqual(english.settings?.last, written.settings?.last)
        XCTAssertEqual([english.engine?.newTask, english.taskOptions, english.taskInfo].map { $0?.first?.title }, ["New", "Option", "Info"])
        XCTAssertEqual(english.accounts?.first?.title, "Account")
        XCTAssertEqual(english.operation?.browser?.title, "Browser")
        XCTAssertEqual(english.operation?.browser?.toolbar?.map(\.title), ["Media", "\u{5176}\u{4ED6}"])
        XCTAssertEqual(english.permissions.web?.linkMenu?.map(\.title), [nil, "Keep it"])
        XCTAssertEqual(english.allPermissions.network, written.allPermissions.network)

        XCTAssertEqual(written.localized(for: ["zh-Hant-TW", "en"]).name, "\u{793A}\u{7BC4}")
        XCTAssertEqual(written.localized(for: ["zh-Hant-TW", "en"]).textLanguage, "zh-Hant")
        XCTAssertEqual(english.programTexts, ["\u{8655}\u{7406}\u{4E2D}": "Working"], "for the plug-in's own programs")
        XCTAssertEqual(written.localized(for: ["zh-Hant-TW"]).programTexts, [:], "the original needs none")
        XCTAssertEqual(written.localized(for: ["tlh"]).name, "ghItlh", "a language the app itself does not have")
        XCTAssertEqual(written.localized(for: ["fr"]).name, "Demo")
        XCTAssertEqual(Set(english.allNames), Set(written.allNames), "found by any of its names, whatever the reader's language")
        XCTAssertTrue(Set(english.allNames).isSuperset(of: ["Demo", "ghItlh", "\u{793A}\u{7BC4}"]))
        XCTAssertEqual(try JSONDecoder().decode(PluginManifest.self, from: JSONEncoder().encode(written)), written)
    }

    func testTheDefaultMark() throws {
        let text = Self.plugin.replacingOccurrences(of: #""language": "zh-Hant","#, with: #""language": "zh-Hant", "defaultLanguage": "ja","#)
        let folder = try plugin(["plugin.json": text, "locales/en.json": Self.english, "locales/ja.json": #"{ "name": "\#u{30C7}\#u{30E2}" }"#])
        let manifest = try PluginManifest.load(from: folder)
        XCTAssertEqual(manifest.localized(for: ["fr"]).name, "\u{30C7}\u{30E2}")
        XCTAssertEqual(manifest.localized(for: ["fr", "en"]).name, "Demo", "the user's own languages come first")

        for (bad, why) in [(#""defaultLanguage": "ko","#, "there are no texts in that language"), (#""defaultLanguage": "\#u{65E5}\#u{6587}","#, "isn't a language code")] {
            let folder = try plugin(["plugin.json": Self.plugin.replacingOccurrences(of: #""type": "task","#, with: #""type": "task", "# + bad)])
            XCTAssertThrowsError(try PluginManifest.load(from: folder)) { XCTAssertTrue($0.localizedDescription.contains(why), $0.localizedDescription) }
        }
    }

    func testMistakesInTranslationsAreSaid() throws {
        let misspelt = try PluginManifest.load(from: plugin(["plugin.json": Self.plugin, "locales/en.json": """
        { "settings": { "qualty": { "title": "Quality" }, "quality": { "options": { "4k": "4K" } } }, "accounts": { "x": "X" }, "browser": { "toolbar": { "y": "Y" } } }
        """]))
        XCTAssertEqual(misspelt.unusedTexts, ["locales/en.json: settings.qualty", "locales/en.json: settings.quality.options.4k",
                                              "locales/en.json: accounts.x", "locales/en.json: browser.toolbar.y"])
        for (file, text, why) in [("locales/english words.json", "{}", "isn't a language code"), ("locales/en.json", #"{ "settings": "x" }"#, "locales/en.json can't be read"),
                                  ("locales/en.json", "{", "locales/en.json can't be read")] {
            XCTAssertThrowsError(try PluginManifest.load(from: plugin(["plugin.json": Self.plugin, file: text]))) {
                XCTAssertTrue($0.localizedDescription.contains(why), $0.localizedDescription)
            }
        }
        // Pages may keep their own in folders below, and other files are not looked at.
        XCTAssertNil(try PluginManifest.load(from: plugin(["plugin.json": Self.plugin, "locales/en/page.json": "[]", "locales/README.md": "x"])).locales)
    }

    @MainActor func testAGopeedExtensionsLanguageIsUnknownUntilSomeoneSays() throws {
        let theirs = #"{ "name": "pan", "author": "a", "title": "\#u{7DB2}\#u{76E4}\#u{4E0B}\#u{8F09}", "description": "\#u{8AAA}\#u{660E}", "version": "1.0.0", "locales": 3, "settings": [ { "name": "ua", "title": "\#u{4EE3}\#u{7406}", "type": "string" } ], "scripts": [ { "event": "onResolve", "match": { "urls": ["*://a.test/*"] }, "entry": "i.js" } ] }"#
        let alone = try PluginManifest.load(from: plugin(["manifest.json": theirs, "i.js": "", "locales/en.json": "[]"]))
        XCTAssertNil(alone.language)
        XCTAssertNil(alone.locales, "a folder of its author's, not ours")
        XCTAssertEqual(alone.localized(for: ["en-US"]).name, "\u{7DB2}\u{76E4}\u{4E0B}\u{8F09}")
        XCTAssertNil(alone.localized(for: ["en-US"]).textLanguage)

        let record = """
        { "id": "pan", "name": "pan", "version": "1.0.0", "compat": "gopeed@2", "permissions": { "network": ["a.test"] }, "language": "zh-Hant",
          "locales": { "en": { "name": "Cloud drive", "settings": { "ua": { "title": "User agent" } } } } }
        """
        let ported = try plugin(["manifest.json": theirs, "i.js": "", "plugin.json": record])
        let english = try PluginManifest.load(from: ported).localized(for: ["en-US"])
        XCTAssertEqual([english.name, english.summary, english.settings?.first?.title], ["Cloud drive", "\u{8AAA}\u{660E}", "User agent"])
        XCTAssertEqual(try PluginManifest.load(from: ported).localized(for: ["fr"]).name, "Cloud drive")

        // The conversion is kept on disk as written: another language later is not stuck with the first.
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        func registry(_ language: String) -> PluginRegistry { PluginRegistry(layout: layout, builtinDirectory: nil, languages: [language]) }
        try registry("en").install(from: ported, namespace: "test")
        for (language, name) in [("en", "Cloud drive"), ("zh-Hant-TW", "\u{7DB2}\u{76E4}\u{4E0B}\u{8F09}"), ("en-GB", "Cloud drive")] {
            let installed = try XCTUnwrap(registry(language).plugin("test/pan"))
            XCTAssertEqual(installed.manifest.name, name)
            XCTAssertEqual(installed.languages, [language])
        }
    }

    func testAUserscriptBringsItsOwnTranslations() throws {
        let script = """
        // ==UserScript==
        // @name         Wide
        // @name:ja      \u{30EF}\u{30A4}\u{30C9}
        // @name:zh_TW   \u{52A0}\u{5BEC}
        // @name:x       no language
        // @description  Makes it wide
        // @description:ja  \u{5E83}\u{304F}\u{3059}\u{308B}
        // @version 1
        // @match https://a.test/*
        // ==/UserScript==
        """
        let manifest = try PluginManifest.load(from: plugin(["wide.user.js": script]))
        XCTAssertEqual(manifest.locales?.keys.sorted(), ["ja", "zh-TW"])
        XCTAssertEqual(manifest.localized(for: ["ja-JP"]).summary, "\u{5E83}\u{304F}\u{3059}\u{308B}")
        XCTAssertEqual(manifest.localized(for: ["zh-Hant-TW"]).name, "\u{52A0}\u{5BEC}")
        XCTAssertEqual(manifest.localized(for: ["zh-Hant-TW"]).summary, "Makes it wide")
        XCTAssertEqual(manifest.localized(for: ["fr"]).name, "Wide")

        // A name the store gave takes the place of all of the script's, in every language.
        let record = #"{ "id": "wide", "name": "\#u{5BEC}\#u{87A2}\#u{5E55}", "version": "1", "compat": "userscript@1", "permissions": { "network": [] }, "language": "zh-Hant", "locales": { "en": { "name": "Widescreen" } } }"#
        let named = try PluginManifest.load(from: plugin(["wide.user.js": script, "plugin.json": record]))
        XCTAssertEqual(named.localized(for: ["ja-JP"]).name, "\u{5BEC}\u{87A2}\u{5E55}")
        XCTAssertEqual(named.localized(for: ["ja-JP"]).summary, "\u{5E83}\u{304F}\u{3059}\u{308B}")
        XCTAssertEqual(named.localized(for: ["en"]).name, "Widescreen")
    }

    /// The built-in, preinstalled and sample plug-ins (scripts/check-localization.py checks that nothing is missing).
    func testOurOwnPluginsAreTranslated() throws {
        let top = sourceFile(#filePath).appendingPathComponent("../../../../..").standardizedFileURL
        var count = 0
        for folder in ["App/BuiltinPlugins", "App/PreinstalledPlugins", "Samples"] {
            let folder = top.appendingPathComponent(folder)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { throw XCTSkip("not in the app's repository") }
            for name in names.sorted() {
                let plugin = folder.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: plugin.appendingPathComponent("plugin.json").path) else { continue }
                let manifest = try PluginManifest.load(from: plugin)
                XCTAssertEqual(manifest.unusedTexts, [], name)
                XCTAssertEqual(manifest.localized(for: ["en-GB"]).textLanguage, "en", name)
                XCTAssertEqual(manifest.localized(for: ["tlh"]).summary, manifest.summary, name)
                let chinese = manifest.localized(for: ["zh-Hant-TW"])
                XCTAssertEqual(chinese.textLanguage, "zh-Hant", name)
                XCTAssertNotNil(chinese.summary?.range(of: "\\p{Han}", options: .regularExpression) ?? chinese.name.range(of: "\\p{Han}", options: .regularExpression), name)
                count += 1
            }
        }
        XCTAssertEqual(count, 10)
    }
}
