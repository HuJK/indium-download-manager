import DMCore
import Foundation

/// The `plugin.json` a store puts next to a ported extension's own files (`RegistryEntry.port`): the id it
/// has in the store and the reviewed permissions. The app reads it as the extension's record
/// (`GopeedConversion`, `UserscriptConversion`); without it the id would come from the extension's author
/// and name ("monkeyWie.youtube"), which need not be one a store can use.
struct PortRecord: Encodable {
    var id: String
    /// The id again: the extension's own name counts.
    var name: String
    var version: String
    var author: String?
    var summary: String?
    var compat: String
    var permissions: MarketJSON
    /// What the extension's own files cannot say (Gopeed), or say worse.
    var language: String?
    var defaultLanguage: String?
    var locales: [String: PluginTexts]?

    init(_ entry: RegistryEntry, _ port: RegistryEntry.Port, version: String) {
        id = entry.id
        name = port.name ?? entry.id
        self.version = version
        author = port.author
        summary = port.summary
        compat = port.compat
        permissions = port.permissions
        language = port.language
        defaultLanguage = port.defaultLanguage
        locales = port.locales
    }

    func write(to stage: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: stage.appendingPathComponent("plugin.json"), options: .atomic)
    }
}

/// A Gopeed extension as a store's plugin: its files as they are, plus the record.
public enum GopeedPacker {
    public static func pack(stage: URL, entry: RegistryEntry) throws {
        func fail(_ reason: String) -> MarketError { .invalidRegistryEntry(file: "\(entry.id).json", reason: reason) }
        guard let port = entry.port, port.compat == GopeedConversion.compat else { throw fail("not a Gopeed port") }
        guard let version = try? GopeedManifestSummary.load(from: stage).version else {
            throw fail("the bundle has no readable manifest.json with a version (a Gopeed extension)")
        }
        try PortRecord(entry, port, version: version).write(to: stage)
        // What the app will make of it.
        let manifest = try PluginManifest.load(from: stage)
        guard manifest.id == entry.id, manifest.operation != nil || manifest.engine != nil else {
            throw fail("the app finds nothing in it to run (manifest.json \"scripts\")")
        }
    }
}
