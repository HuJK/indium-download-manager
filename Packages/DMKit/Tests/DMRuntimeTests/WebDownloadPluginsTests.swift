import DMCore
@testable import DMRuntime
import DMTestSupport
import Foundation
import XCTest

/// The two preinstalled plugins with a browser say themselves what in a page is a download (plan section 10): the same
/// answers from both, by each one's own settings.
@MainActor
final class WebDownloadPluginsTests: XCTestCase {
    private static let ids = ["official/webdownload", "official/web-media"]
    private var root: URL!
    private var registry: PluginRegistry!
    private let logs = LogCollector()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("web-plugins-\(UUID().uuidString)")
        let plugins = sourceFile(#filePath).appendingPathComponent("../../../../../App/PreinstalledPlugins").standardizedFileURL
        guard FileManager.default.fileExists(atPath: plugins.path) else { throw XCTSkip("not in the app's repository") }
        registry = PluginRegistry(layout: StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support")),
                                  builtinDirectory: nil, preinstalled: .init(directory: plugins, namespace: "official"))
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// Whether the plugin asks for a task for the request of the event, with these settings instead of its own.
    private func asks(_ id: String, _ changed: [String: JSONValue] = [:], url: String = "https://a.test/get?id=1", asked: Bool = false,
                      _ response: [String: JSHostValue]) async throws -> Bool {
        let plugin = try XCTUnwrap(registry.plugin(id), id)
        var settings = Dictionary((plugin.manifest.settings ?? []).compactMap { field in field.value.map { (field.name, $0) } }) { first, _ in first }
        settings.merge(changed) { _, new in new }
        let host = OperationLogicHost { plugin in
            PluginScriptContext(plugin: plugin, settings: settings, storage: self.registry.storage(for: plugin.id), transport: StubTransport(), logger: self.logs.logger)
        }
        var taken = 0, made = 0
        host.takeRequest = { _, ref in
            XCTAssertEqual(ref, "r_1")
            taken += 1
            return PluginRequestRef(request: TaskRequest(url: URL(string: url)!))
        }
        host.create = { proposal in
            XCTAssertEqual(proposal.files.map(\.request.url.absoluteString), [url])
            made += 1
            return .null
        }
        let heard = await host.heard(plugin, "download", .object(["ref": .string("r_1"), "asked": .bool(asked), "url": .string(url), "response": .object(response)]))
        XCTAssertTrue(heard, id)
        XCTAssertEqual(taken, made, id)
        host.stopAll()
        return made == 1
    }

    private let page: [String: JSHostValue] = ["attachment": .bool(false), "canShow": .bool(true), "name": .string("get"), "status": .number(200)]

    private func check(_ expected: Bool, _ settings: [String: JSONValue] = [:], url: String = "https://a.test/get?id=1", asked: Bool = false,
                       response: [String: JSHostValue] = [:], line: UInt = #line) async throws {
        for id in Self.ids {
            let got = try await asks(id, settings, url: url, asked: asked, page.merging(response) { _, new in new })
            XCTAssertEqual(got, expected, id, line: line)
        }
    }

    func testOutOfTheBoxAttachmentsAndWhatCannotBeShownAreDownloads() async throws {
        try await check(false)
        try await check(true, response: ["attachment": .bool(true)])
        try await check(true, response: ["canShow": .bool(false)])
        try await check(false, response: ["size": .number(9e9)])
        try await check(false, url: "https://a.test/a.zip")
        // The user or the page wants a download: nothing to judge.
        try await check(true, asked: true)
    }

    /// Web Media asks about whatever goes full screen, named after the page; the detection is on until somebody turns it off.
    func testWhatGoesFullScreenIsOffered() async throws {
        let plugin = try XCTUnwrap(registry.plugin("official/web-media"))
        let host = OperationLogicHost { plugin in
            PluginScriptContext(plugin: plugin, settings: [:], storage: self.registry.storage(for: plugin.id), transport: StubTransport(), logger: self.logs.logger)
        }
        var detects: Bool?, made: [PluginTaskProposal] = []
        host.browser = { _, action, args in
            guard action == "detect" else { return .null }
            if let on = args["on"]?.boolValue { detects = on }
            return detects.map { .bool($0) } ?? .null
        }
        host.takeRequest = { _, ref in PluginRequestRef(request: TaskRequest(url: URL(string: "https://a.test/\(ref)")!)) }
        host.create = { made.append($0); return .null }
        for (ref, media, url, type) in [("1", "hls", "https://a.test/list?id=1", nil), ("2", "video", "https://a.test/film.webm", nil),
                                        ("3", "video", nil, "video/mp4"), ("4", "mse", nil, nil)] as [(String, String, String?, String?)] {
            _ = await host.dispatch(plugin, "fullscreen", .object([
                "ref": .string(ref), "media": .string(media), "url": url.map { .string($0) } ?? .null, "title": .string("A film"),
                "response": .object(type.map { ["type": .string($0)] } ?? [:])]))
        }
        XCTAssertEqual(detects, true)
        XCTAssertEqual(made.map(\.name), Array(repeating: "A film", count: 4))
        XCTAssertEqual(made.map { $0.files.first?.name }, ["A film.mp4", "A film.webm", "A film.mp4", "A film.mp4"])
        host.stopAll()
    }

    func testEachRuleCanBeTurnedOff() async throws {
        let off: [String: JSONValue] = ["attachments": .bool(false), "unshowable": .bool(false)]
        try await check(false, off, response: ["attachment": .bool(true), "canShow": .bool(false)])
        try await check(true, off, asked: true)
    }

    func testSizeAndExtensions() async throws {
        let size: [String: JSONValue] = ["largerThan": .number(50)]
        try await check(true, size, response: ["size": .number(50_000_001)])
        try await check(false, size, response: ["size": .number(50_000_000)])
        try await check(false, size)
        // As typed, with every comma there is.
        let types: [String: JSONValue] = ["extensions": .string(".PDF, mp4\u{FF0C}iso\u{3001}tar.gz")]
        for name in ["doc.pdf", "clip.MP4", "a.iso", "b.tar.gz"] { try await check(true, types, response: ["name": .string(name)]) }
        try await check(true, types, url: "https://a.test/doc.PDF?x=1.html")
        for name in ["pdf", "a.gz", "a.html"] { try await check(false, types, response: ["name": .string(name)]) }
    }

    /// Links other apps take stay in the page until the user turns them on.
    func testOtherAppsOpenAsTheSettingSays() async throws {
        for id in Self.ids {
            let plugin = try XCTUnwrap(registry.plugin(id), id)
            XCTAssertEqual(plugin.manifest.operation?.permissions.web?.leaving, .event, id)
            let field = plugin.manifest.settings?.first { $0.name == "openApps" }
            XCTAssertEqual(field?.value, .bool(false), id)
            for on in [false, true] {
                let host = OperationLogicHost { plugin in
                    PluginScriptContext(plugin: plugin, settings: ["openApps": .bool(on)], storage: self.registry.storage(for: plugin.id),
                                        transport: StubTransport(), logger: self.logs.logger)
                }
                let answer = await host.dispatch(plugin, "openApp", .object(["url": .string("https://a.test/")]))
                XCTAssertEqual(answer?.boolValue, on, id)
                host.stopAll()
            }
        }
    }

    /// Without an answer (no handler, or it failed) the app goes by what every browser does.
    func testWhetherAnEventWasHeard() async throws {
        let plugin = try XCTUnwrap(registry.plugin(Self.ids[0]))
        let host = OperationLogicHost { plugin in
            PluginScriptContext(plugin: plugin, settings: [:], storage: self.registry.storage(for: plugin.id), transport: StubTransport(), logger: self.logs.logger)
        }
        let unknown = await host.heard(plugin, "menu", .object([:]))
        XCTAssertFalse(unknown, "no handler")
        let failed = await host.heard(plugin, "download", .object(["ref": .string("r_1")]))
        XCTAssertFalse(failed, "no response in it: the handler throws")
        host.stopAll()
    }
}
