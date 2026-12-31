import DMCore
@testable import DMRuntime
import DMTestSupport
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

/// Plugin format v2, the Gopeed conversion, the operation logic's resolve and the two plugin engines
/// (stage 3 of docs/architecture-next.md).
@MainActor
final class PluginFormatTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var registry: PluginRegistry!
    private var blobs: GopeedBlobRegistry!
    private let logs = LogCollector()

    private var jar: MemoryCookieJar?

    override func setUp() async throws {
        StubTransport.reset()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-format-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: StubTransport()))
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        blobs = GopeedBlobRegistry(directory: root.appendingPathComponent("blobs"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Manifest and conversion

    func testGopeedExtensionConvertsToATaskPlugin() throws {
        let manifest = try PluginManifest.load(from: GopeedEventTests.fixtures.appendingPathComponent("task-events"))
        XCTAssertEqual(manifest.id, "fixtures.task-events")
        XCTAssertEqual(manifest.type, .task)
        XCTAssertTrue(manifest.isGopeedCompat)
        XCTAssertEqual(manifest.gopeed?.scripts.first?.urls, ["*://files.example.test/page/*"])
        XCTAssertEqual(manifest.operation?.modules, ["gopeed"])
        XCTAssertNil(manifest.engine, "its task scripts are the shared Task's to run")
        XCTAssertEqual(manifest.operation?.permissions.storage, true)
        XCTAssertEqual(manifest.gopeed?.identity, "fixtures@task-events")
        XCTAssertEqual(manifest.gopeed?.scripts.map(\.event), ["onResolve", "onStart", "onError", "onDone"])
        XCTAssertEqual(manifest.permissions.network, [HostPattern("*")], "no market record: full build only")
    }

    func testMarketRecordGivesReviewedPermissionsAndSecrets() throws {
        let dir = try copyFixture("settings-storage")
        let record = """
        { "id": "settings", "compat": "gopeed@2", "permissions": { "network": ["api.example.test"] },
          "settings": [ { "name": "token", "type": "secret" } ], "unsupported": ["its own proxy"] }
        """
        try Data(record.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        let manifest = try PluginManifest.load(from: dir)
        XCTAssertEqual(manifest.id, "settings")
        XCTAssertEqual(manifest.operation?.permissions.network, [HostPattern("api.example.test")])
        XCTAssertEqual(manifest.settings?.first { $0.name == "token" }?.kind, .secret)
        XCTAssertEqual(manifest.unsupported, ["its own proxy"])
    }

    func testDeclaredFieldKinds() throws {
        let json = """
        { "id": "f", "name": "f", "version": "1", "type": "task",
          "settings": [ { "name": "q", "title": "Quality", "type": "string", "options": [ { "label": "High", "value": "hi" } ] },
                        { "name": "k", "title": "Key", "type": "secret", "required": true },
                        { "name": "a", "title": "Account", "type": "account", "account": "site" } ],
          "taskOptions": [ { "name": "stop", "title": "Stop seeding", "type": "action" } ],
          "accounts": [ { "id": "site", "type": "web", "start": "https://example.com/login", "doneWhenCookie": "sid" } ] }
        """
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.fields(.settings).map(\.kind), [.select, .secret, .account])
        XCTAssertEqual(manifest.fields(.taskOptions).map(\.kind), [.action])
        XCTAssertEqual(manifest.accounts?.first?.doneWhenCookie, "sid")
    }

    func testRequiredSettingsAndSecretsInTheRegistry() throws {
        let dir = root.appendingPathComponent("src/needs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "needs", "name": "n", "version": "1", "type": "task",
          "settings": [ { "name": "token", "title": "Token", "type": "secret", "required": true } ] }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        let secrets = MemorySecrets()
        registry.secrets = secrets
        let plugin = try registry.install(from: dir, namespace: "local")
        XCTAssertEqual(registry.missingSettings(for: plugin.id).map(\.name), ["token"])
        try registry.setSetting("token", value: .string("s3cret"), for: plugin.id)
        XCTAssertEqual(registry.settingValues(for: plugin.id)["token"], .string("s3cret"))
        XCTAssertTrue(registry.missingSettings(for: plugin.id).isEmpty)
        // Saved together: whoever listens hears of it once, and of nothing when nothing changed.
        var heard: [SettingsChange] = []
        registry.onSettingChange = { id, change in XCTAssertEqual(id, plugin.id); heard.append(change) }
        try registry.saveSettings(["token": .string("s3cret")], for: plugin.id)
        XCTAssertTrue(heard.isEmpty)
        try registry.saveSettings(["token": .string("new")], for: plugin.id)
        XCTAssertEqual(heard, [SettingsChange(settings: ["token": .string("new")], changed: ["token"])])
        let file = layout.pluginStateDir.appendingPathComponent("local__needs/settings.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "a secret is not written with the settings")
        registry.setEnabled(plugin.id, false)
        XCTAssertTrue(registry.enabledPlugins.isEmpty)
        try registry.uninstall(plugin.id)
        XCTAssertNil(secrets.values["plugin:local/needs:token"])
    }

    /// What it runs ends a moment after it was removed, and still has something to say, or to keep.
    func testNothingOfARemovedPluginComesBack() throws {
        let dir = root.appendingPathComponent("src/gone")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{ "id": "gone", "name": "n", "version": "1", "type": "task" }"#.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        let id = try registry.install(from: dir, namespace: "local").id, storage = registry.storage(for: id)
        registry.log(id, LogLine(by: .plugin, level: .info, "before"))
        try storage.set("token", "s3cret")
        let folder = registry.stateFile("", for: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("storage.json").path))

        try registry.uninstall(id)
        registry.log(id, LogLine(by: .app, level: .info, "it ended"))
        try storage.set("last", "1")
        // A script of it in an open page asks for its storage anew, a page on its way out for its website data.
        try registry.storage(for: id).set("late", "1")
        XCTAssertNotEqual(registry.webDataStoreID(for: id), registry.webDataStoreID(for: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        // Installed again, it begins with nothing.
        try registry.install(from: dir, namespace: "local")
        XCTAssertEqual(registry.logLines(id), [])
        XCTAssertEqual(registry.storage(for: id).keys(), [])
        try storage.set("last", "2")
        XCTAssertEqual(registry.storage(for: id).keys(), [])
        registry.log(id, LogLine(by: .plugin, level: .info, "after"))
        XCTAssertEqual(registry.logLines(id).map(\.text), ["after"])
    }

    func testPluginEnginesInEngineSelection() throws {
        XCTAssertNil(EngineDeclaration.plugin(try registry.install(from: try copyFixture("task-events"), namespace: "local")), "a Gopeed extension has no engine of its own")
        let dir = root.appendingPathComponent("src/own-engine")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{ "id": "own-engine", "name": "O", "version": "1", "type": "task", "engine": { "env": "js", "entry": "a.js", "accepts": { "urls": ["*://files.example.test/direct/*"] } } }"#.utf8)
            .write(to: dir.appendingPathComponent("plugin.json"))
        let plugin = try registry.install(from: dir, namespace: "local")
        let declaration = try XCTUnwrap(EngineDeclaration.plugin(plugin))
        let selector = EngineSelector(declarations: EngineDeclaration.builtins + [declaration])
        let page = TaskRequest(url: URL(string: "https://files.example.test/direct/1")!)
        let other = TaskRequest(url: URL(string: "https://elsewhere.test/a.bin")!)
        XCTAssertEqual(try selector.select(.auto, for: [page]), .chosen(plugin.engineRef!), "a pattern beats the scheme")
        XCTAssertEqual(try selector.select(.auto, for: [other]), .chosen(.http))
        XCTAssertEqual(try selector.select(.ask, for: [other]), .ask([.http, .libcurl]), "not offered for any link")
        XCTAssertEqual(try selector.select(.named(plugin.id), for: [other]), .chosen(plugin.engineRef!),
                       "its own resolved tasks can name it")
    }

    // MARK: Converted Gopeed extensions

    func testGopeedTaskRunsOnStartDownloadsOnErrorContinueAndOnDone() async throws {
        StubTransport.stubJSON("https://api.example.test/link?id=a", #"{"url":"https://cdn.example.test/a?sig=expired"}"#)
        StubTransport.stub("https://cdn.example.test/a?sig=expired", .init(status: 403, body: Data("no".utf8)))
        StubTransport.stub("https://cdn.example.test/a?sig=fresh", .init(body: Data("payload".utf8)))
        let plugin = try registry.install(from: try copyFixture("task-events"), namespace: "local")
        setUpGopeed(hosts: ["api.example.test", "cdn.example.test"])

        let task = try await finished(try await coordinator.make("https://files.example.test/page/1"))
        XCTAssertEqual(task.engine, .gopeed)
        XCTAssertEqual(task.entries[0].state, .completed, task.entries[0].error ?? "")
        XCTAssertEqual(task.entries[0].request.url.absoluteString, "https://cdn.example.test/a?sig=fresh", "onError renewed it")
        XCTAssertEqual(task.entries[0].request.labels["started"], "2", "continue() begins with onStart again")
        let saved = layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(task.entries[0].savedPath))
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "payload")
        try await waitUntil("onDone ran") { self.registry.storage(for: plugin.id).get("done") != nil }
        XCTAssertEqual(registry.storage(for: plugin.id).get("done"), "https://cdn.example.test/a?sig=fresh")
        XCTAssertEqual(StubTransport.requests.filter { $0.url.host == "cdn.example.test" }.last?.headers["x-token"], "renewed")
    }

    func testGopeedBlobsAreProducedByTheTasksOwnEngine() async throws {
        try GopeedEventTests.stubMedia()
        try registry.install(from: try copyFixture("blob-merge"), namespace: "local")
        setUpGopeed(hosts: ["media.example.test"])

        let task = try await finished(try await coordinator.make("https://media.example.test/watch/1"))
        XCTAssertEqual(task.engine, .gopeed)
        XCTAssertEqual(task.entries.map(\.state), Array(repeating: .completed, count: 3), "\(task.entries.compactMap(\.error))")
        XCTAssertEqual(task.entries.compactMap(\.savedPath).sorted(), ["pack/factory.mp4", "pack/note.txt", "pack/video.mp4"])
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("pack/note.txt"), encoding: .utf8),
                       "hello world")
        XCTAssertEqual(task.entries.first { $0.savedPath == "pack/video.mp4" }?.request.labels["refreshed"],
                       "1", "onStart made a fresh blob before the merge")
    }

    // MARK: Several Gopeed extensions

    /// A Gopeed extension of a few lines, installed after the ones before it.
    @discardableResult
    private func extensionOf(_ name: String, _ scripts: [(event: String, match: String)], _ js: String) throws -> InstalledPlugin {
        let dir = root.appendingPathComponent("src/\(name)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let list = scripts.map { #"{ "event": "\#($0.event)", "match": \#($0.match), "entry": "index.js" }"# }.joined(separator: ", ")
        try Data(#"{ "name": "\#(name)", "author": "t", "version": "1.0.0", "scripts": [\#(list)] }"#.utf8).write(to: dir.appendingPathComponent("manifest.json"))
        try Data(js.utf8).write(to: dir.appendingPathComponent("index.js"))
        return try registry.install(from: dir, namespace: "local")
    }

    private static let site = #"{ "urls": ["*://site.example.test/*"] }"#
    private static let marked = #"{ "labels": ["mark"] }"#

    /// "every Gopeed extension that matches runs in install order on one shared request; the last result counts".
    func testOnResolveIsARelay() async throws {
        // Installed first, though its name comes last.
        let first = try extensionOf("zz-first", [("onResolve", Self.site)], """
        gopeed.events.onResolve((ctx) => {
          ctx.req.labels.seen = 'first';
          ctx.res = { name: 'one', files: [{ name: '1.bin', req: { url: 'https://cdn.example.test/1.bin' } }] };
        });
        """)
        try extensionOf("broken", [("onResolve", Self.site)], "gopeed.events.onResolve(() => { throw new Error('oops'); });")
        let last = try extensionOf("aa-last", [("onResolve", Self.site)], """
        gopeed.events.onResolve((ctx) => {
          ctx.req.labels.seen += '+last';
          if (ctx.req.url.endsWith('/both')) ctx.res = { files: [{ name: ctx.req.labels.seen + '.bin', req: { url: 'https://cdn.example.test/2.bin' } }] };
        });
        """)
        XCTAssertEqual(registry.gopeedExtensions.map(\.id), [first.id, "local/t.broken", last.id])
        setUpGopeed(hosts: ["*"])
        var made = try await resolve("https://site.example.test/both")
        XCTAssertEqual(made.engine, .gopeed)
        XCTAssertEqual(made.answer.plugin, last.id)
        XCTAssertEqual(made.files.map(\.name), ["first+last.bin"], "the second saw what the first did")
        made = try await resolve("https://site.example.test/one")
        XCTAssertEqual(made.answer.plugin, first.id)
        XCTAssertEqual(made.answer.name, "one")
    }

    func testAnExtensionThatOnlyChangesTheRequestStillResolves() async throws {
        try extensionOf("rewrite", [("onResolve", Self.site)], """
        gopeed.events.onResolve((ctx) => { ctx.req.url = 'https://cdn.example.test/real.bin'; ctx.req.extra = { header: { Referer: 'https://site.example.test/' } }; });
        """)
        setUpGopeed(hosts: ["*"])
        let made = try await resolve("https://site.example.test/x")
        XCTAssertEqual(made.files.map(\.request.url.absoluteString), ["https://cdn.example.test/real.bin"])
        XCTAssertEqual(made.files.first?.request.headers["Referer"], "https://site.example.test/")
        XCTAssertEqual(made.files.first?.request.rawURL?.absoluteString, "https://site.example.test/x")
    }

    /// Two extensions work on one task: each event goes through both, and any of them may say to go on.
    func testATaskRunsThroughEveryExtensionItMatches() async throws {
        StubTransport.stub("https://cdn.example.test/a?try=1", .init(status: 403))
        StubTransport.stub("https://cdn.example.test/a?try=2", .init(body: Data("payload".utf8)))
        let events = ["onStart", "onError", "onDone"].map { ($0, Self.marked) }
        let one = try extensionOf("z-one", [("onResolve", Self.site)] + events, """
        gopeed.events.onResolve((ctx) => { ctx.res = { files: [{ name: 'a.bin', req: { url: 'https://cdn.example.test/a', labels: { mark: '1', order: '' } } }] }; });
        gopeed.events.onStart((ctx) => { const r = ctx.task.meta.req; r.labels.order += '1'; });
        gopeed.events.onError((ctx) => { ctx.task.meta.req.labels.order += 'e'; });
        gopeed.events.onDone((ctx) => { gopeed.storage.set('done', ctx.task.meta.req.labels.order); throw new Error('nobody minds'); });
        """)
        let two = try extensionOf("a-two", events, """
        gopeed.events.onStart((ctx) => {
          const r = ctx.task.meta.req, n = Number(r.labels.n || 0) + 1;
          r.labels.order += '2'; r.labels.n = String(n); r.url = 'https://cdn.example.test/a?try=' + n;
        });
        gopeed.events.onError((ctx) => { ctx.task.continue(); });
        gopeed.events.onDone((ctx) => { gopeed.storage.set('done', ctx.task.meta.req.labels.order); });
        """)
        setUpGopeed(hosts: ["*"])
        let task = try await finished(try await coordinator.make("https://site.example.test/x"))
        XCTAssertEqual(task.engine, .gopeed)
        XCTAssertEqual(task.source.pluginID, one.id)
        XCTAssertEqual(task.entries[0].state, .completed, task.entries[0].error ?? "")
        for plugin in [one, two] { XCTAssertEqual(registry.storage(for: plugin.id).get("done"), "12e12", plugin.id) }
    }

    /// `MessageError` in onStart fails the task, and onError hears of it, as in Gopeed.
    func testAMessageInOnStartGoesToOnError() async throws {
        StubTransport.stub("https://cdn.example.test/a", .init(body: Data("payload".utf8)))
        try extensionOf("login", [("onResolve", Self.site), ("onStart", Self.marked), ("onError", Self.marked)], """
        gopeed.events.onResolve((ctx) => {
          const n = ctx.req.url.endsWith('/fixable') ? 'fix' : 'no';
          ctx.res = { files: [{ name: 'a.bin', req: { url: 'https://cdn.example.test/a', labels: { mark: n } } }] };
        });
        gopeed.events.onStart((ctx) => { if (ctx.task.meta.req.labels.mark !== 'ok') throw new MessageError('Sign in first'); });
        gopeed.events.onError((ctx) => {
          if (ctx.task.meta.req.labels.mark === 'fix' && ctx.error.message === 'Sign in first') { ctx.task.meta.req.labels.mark = 'ok'; ctx.task.continue(); }
        });
        """)
        setUpGopeed(hosts: ["*"])
        let bad = try await coordinator.make("https://site.example.test/x"), good = try await coordinator.make("https://site.example.test/fixable")
        let failed = try await finished(bad), fine = try await finished(good)
        XCTAssertEqual(failed.entries[0].error, "Sign in first")
        XCTAssertEqual(fine.entries[0].state, .completed, fine.entries[0].error ?? "")
    }

    /// A blob of onResolve's is a handle: shown in words, and its runtime goes to the task, or ends.
    func testABlobOfOnResolveIsAHandle() async throws {
        try extensionOf("maker", [("onResolve", Self.site)], """
        gopeed.events.onResolve(async (ctx) => {
          const make = (text) => gopeed.runtime.blob.createObjectURL(() => new ReadableStream({ start(c) { c.enqueue(text); c.close(); } }), { contentType: 'text/plain', size: 5 });
          ctx.res = { name: 'made', files: [{ name: 'one.txt', req: { url: await make('uno..') } }, { name: 'two', req: { url: await make('dos..') } }] };
        });
        """)
        setUpGopeed(hosts: ["*"])
        let url = "https://site.example.test/x", left = try await resolve(url)
        XCTAssertTrue(left.answer.handles[0]?.stringify().hasPrefix("Content made by the plug-in\none.txt") == true, left.answer.handles[0]?.stringify() ?? "")
        XCTAssertFalse(left.answer.handles[0]?.stringify().contains("blob:") == true)
        XCTAssertEqual(blobs.liveRuntimeCount, 1)
        left.release()
        try await waitUntil("the user cancelled: its runtime ends") { self.blobs.liveRuntimeCount == 0 }
        XCTAssertNotNil(left.answer.handles[0]?.gone)

        let task = try await finished(try await coordinator.make(url))
        XCTAssertEqual(task.entries.map(\.state), [.completed, .completed], task.entries.compactMap(\.error).joined())
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("made/one.txt"), encoding: .utf8), "uno..")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("made/two.txt"), encoding: .utf8), "dos..", "the ending of its type")
        try await waitUntil("the tasks have their files: its runtime ends") { self.blobs.liveRuntimeCount == 0 }
    }

    /// An extension for every task (tor's `*://*/*`) hears of a link nobody works out, but takes none from others.
    func testAnExtensionForEveryTaskTakesPlainLinks() async throws {
        StubTransport.stub("https://plain.example.test/a.bin", .init(body: Data("payload".utf8)))
        let plugin = try extensionOf("every", [("onStart", #"{ "urls": ["*://*/*"] }"#)], """
        gopeed.events.onStart((ctx) => { ctx.task.meta.req.extra = { header: { 'X-By': 'every' } }; });
        """)
        setUpGopeed(hosts: ["*"])
        let made = try await resolve("https://plain.example.test/a.bin")
        XCTAssertEqual(made.engine, .gopeed)
        XCTAssertNil(made.answer.files)
        let task = try await finished(try await coordinator.make("https://plain.example.test/a.bin"))
        XCTAssertEqual(task.entries[0].state, .completed, task.entries[0].error ?? "")
        XCTAssertEqual(StubTransport.requests.last { $0.url.host == "plain.example.test" }?.headers["x-by"], "every")
        registry.setEnabled(plugin.id, false)
        coordinator.declare(.gopeed(registry.gopeedExtensions))
        let off = try await resolve("https://plain.example.test/a.bin")
        XCTAssertEqual(off.engine, .http)
    }

    /// What several extensions may reach together: any may allow, none may be overruled when it says no.
    func testTheRulesOfSeveralExtensions() {
        let site = FirewallRules(hosts: [HostPattern("site.test")]), every = FirewallRules(hosts: [HostPattern("*")])
        let careful = every.after(FirewallRules(names: [.init(hosts: [HostPattern("ads.test")])]))
        func allows(_ rules: [FirewallRules], _ host: String) -> Bool { NetworkPolicy(layers: [.shared(rules)]).allows(URL(string: "https://\(host)/")!) }
        XCTAssertTrue(allows([site, every], "cdn.test"))
        XCTAssertFalse(allows([site], "cdn.test"))
        XCTAssertFalse(allows([careful, every], "ads.test"))
        XCTAssertFalse(allows([], "cdn.test"))
    }

    func testWaitingForASubtaskNeedsNoForeground() async throws {
        StubTransport.stubJSON("https://api.example.test/link?id=a", #"{"url":"https://cdn.example.test/a?sig=fresh"}"#)
        StubTransport.stub("https://cdn.example.test/a?sig=fresh", .init(body: Data("payload".utf8), delay: 1))
        try registry.install(from: try copyFixture("task-events"), namespace: "local")
        setUpGopeed(hosts: ["api.example.test", "cdn.example.test"])
        let id = try await coordinator.make("https://files.example.test/page/1")
        try await waitUntil("subtask started") { !self.store.subtasks(of: id).isEmpty }
        XCTAssertTrue(coordinator.foregroundOnlyWork.isEmpty, "no permit is held for a subtask")
        coordinator.appDidEnterBackground()
        XCTAssertEqual(store.task(id)?.entries[0].state, .downloading)
        let task = try await finished(id)
        XCTAssertEqual(task.entries[0].state, .completed)
    }

    // MARK: Native plugins

    func testAnEngineListsDownloadsAndWritesFiles() async throws {
        StubTransport.stub("https://files.example.test/data.bin", .init(body: Data("binary".utf8)))
        let dir = root.appendingPathComponent("src/native")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "native", "name": "Native", "version": "1.0.0", "type": "task",
          "engine": { "env": "js", "entry": "engine.js", "accepts": { "urls": ["*://native.example.test/*"] },
                      "permissions": { "network": ["files.example.test"], "storage": true } },
          "settings": [ { "name": "greeting", "title": "Greeting", "type": "string", "value": "hi" } ] }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        indium.engine.onAdd(async (request, options) => {
          if (request.url.endsWith('/bad')) throw new MessageError('Not this link');
          return { name: 'bundle', files: [
            { name: 'data.bin', request: 'https://files.example.test/data.bin' },
            { name: 'note.txt', request: { url: 'https://files.example.test/data.bin', labels: { text: indium.settings.greeting + ' ' + request.url } } },
          ] };
        });
        indium.engine.onStart(async (start) => {
          const [data, note] = start.descriptor.requests;
          indium.fs.writeText('note.txt', note.labels.text);
          indium.files([{ path: 'note.txt', size: 3, received: 3 }]);
          const child = await indium.create({ files: [{ name: 'data.bin', request: data }] });
          indium.save({ id: child.id });
          indium.storage.set('started', child.id);
        });
        indium.engine.onChild(async (event) => {
          if (event.type === 'finished') { indium.files(event.child.files); indium.state('completed'); }
          if (event.type === 'failed') indium.state({ failed: event.child.error });
        });
        """.utf8).write(to: dir.appendingPathComponent("engine.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        try run(plugin)

        do {
            _ = try await coordinator.make("https://native.example.test/bad")
            XCTFail("expected the plugin's message")
        } catch let error as UserFacingError {
            XCTAssertEqual(error.message, "Not this link")
        }

        let task = try await finished(try await coordinator.make("https://native.example.test/page"))
        XCTAssertEqual(task.engine.id, plugin.id)
        XCTAssertEqual(task.entries.map(\.state), [.completed, .completed], task.entries.compactMap(\.error).joined())
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("bundle/data.bin"), encoding: .utf8), "binary")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("bundle/note.txt"), encoding: .utf8),
                       "hi https://native.example.test/page")
        XCTAssertNotNil(registry.storage(for: plugin.id).get("started"))
    }

    func testAnEngineAsksForALoginBeforeAndAfter() async throws {
        let dir = root.appendingPathComponent("src/member")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "member", "name": "Member site", "version": "1.0.0", "type": "task",
          "engine": { "env": "js", "entry": "engine.js", "accepts": { "urls": ["*://member.example.test/*"] }, "permissions": { "storage": true } },
          "settings": [ { "name": "login", "title": "Account", "type": "account", "account": "site", "required": true } ],
          "accounts": [ { "id": "site", "type": "web", "start": "https://member.example.test/login", "doneWhenCookie": "sid" } ] }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        indium.engine.onAdd(async ({ url }) => {
          if (url.endsWith('/thrown')) throw indium.needsLogin('site');
          if (url.endsWith('/settings')) return indium.needsSettings('Fill in the API key first');
          if (url.endsWith('/login')) return indium.needsLogin();
          return { files: [ { name: 'paid.txt' } ] };
        });
        indium.engine.onStart(async () => {
          const runs = Number(indium.storage.get('runs') || '0') + 1;
          indium.storage.set('runs', String(runs));
          if (runs === 1) { indium.state({ needsLogin: 'site', message: 'The member login has expired' }); return; }
          indium.fs.writeText('paid.txt', 'members only');
          indium.files([{ path: 'paid.txt', size: 12, received: 12 }]);
          indium.state('completed');
        });
        """.utf8).write(to: dir.appendingPathComponent("engine.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        try run(plugin)

        for (path, kind, message) in [("thrown", PluginNeedsUser.Kind.login("site"), nil),
                                      ("login", .login(nil), nil),
                                      ("settings", .settings, "Fill in the API key first")] as [(String, PluginNeedsUser.Kind, String?)] {
            do {
                _ = try await resolve("https://member.example.test/\(path)")
                XCTFail("expected \(path) to need the user")
            } catch let error as PluginNeedsUser {
                XCTAssertEqual(error.pluginID, plugin.id)
                XCTAssertEqual(error.kind, kind, path)
                XCTAssertEqual(error.message, message)
            }
        }

        let id = try await coordinator.make("https://member.example.test/post/1")
        try await waitUntil("the engine asks for a login") { self.store.task(id)?.needsLogin != nil }
        XCTAssertEqual(store.task(id)?.needsLogin, "site")
        XCTAssertEqual(store.task(id)?.state, .needsUser)
        XCTAssertEqual(store.task(id)?.entries.first?.error, "The member login has expired")

        XCTAssertEqual(coordinator.resumeAfterLogin(pluginID: plugin.id, account: "site"), 1)
        let task = try await finished(id)
        XCTAssertEqual(task.entries.first?.state, .completed, task.entries.first?.error ?? "")
        XCTAssertNil(task.needsLogin)
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("paid.txt"), encoding: .utf8), "members only")
    }

    func testManagedCookiesTravelWithRequestsButNeverReachThePlugin() async throws {
        let sid = try XCTUnwrap(HTTPCookie(properties: [.name: "sid", .value: "abc", .domain: "member.example.test", .path: "/"]))
        let jar = MemoryCookieJar([sid])
        self.jar = jar
        coordinator.cookieJar = { _ in jar }
        StubTransport.stub("https://member.example.test/api/me",
                           .init(headers: ["Set-Cookie": "fresh=1; Path=/"], body: Data("me".utf8)))
        StubTransport.stub("https://member.example.test/file.bin", .init(body: Data("payload".utf8)))
        let dir = root.appendingPathComponent("src/member-jar")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "memberjar", "name": "Member site", "version": "1.0.0", "type": "task",
          "engine": { "env": "js", "entry": "engine.js", "accepts": { "urls": ["*://member.example.test/*"] },
                      "permissions": { "network": ["member.example.test"], "cookies": "managed" } } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        indium.engine.onAdd(async () => {
          if (!(await indium.jar.has('member.example.test', 'sid'))) return indium.needsLogin();
          const r = await fetch('https://member.example.test/api/me', { credentials: 'jar' });
          const hidden = r.headers.get('set-cookie') === null;
          let refused = false;
          try { await fetch('https://member.example.test/api/me', { credentials: 'jar', headers: { Cookie: 'x=1' } }); }
          catch (e) { refused = e instanceof TypeError; }
          await fetch('https://member.example.test/api/me');
          await indium.jar.save('first');
          await indium.jar.clear();
          const cleared = !(await indium.jar.has('member.example.test', 'sid'));
          await indium.jar.load('first');
          const back = await indium.jar.has('member.example.test', 'fresh');
          const names = (await indium.jar.list()).join(',');
          return { files: [ { name: [hidden, refused, cleared, back, names].join('-') + '.bin',
                              request: { url: 'https://member.example.test/file.bin', cookies: 'jar' } } ] };
        });
        """.utf8).write(to: dir.appendingPathComponent("engine.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        try run(plugin)

        let task = try await finished(try await coordinator.make("https://member.example.test/post/1"))
        XCTAssertEqual(task.entries.first?.state, .completed, task.entries.first?.error ?? "")
        XCTAssertEqual(task.entries.first?.request.cookies, "jar")
        XCTAssertNil(task.entries.first?.request.headers["Cookie"], "the task record holds no cookie")
        XCTAssertEqual(task.entries.first?.name, "true-true-true-true-first.bin")

        let api = StubTransport.requests.filter { $0.url.path == "/api/me" }
        XCTAssertEqual(api.count, 2, "the request with its own Cookie header was refused before it was sent")
        XCTAssertEqual(api.first?.headers["cookie"], "sid=abc")
        XCTAssertNil(api.last?.headers["cookie"], "a fetch without credentials: 'jar' sends no login")
        let file = try XCTUnwrap(StubTransport.requests.last { $0.url.path == "/file.bin" })
        XCTAssertTrue(file.headers["cookie"]?.contains("sid=abc") == true, file.headers["cookie"] ?? "no cookie")
        XCTAssertTrue(file.headers["cookie"]?.contains("fresh=1") == true, "the cookie a response set was kept")

        // A plugin without permissions.cookies gets neither the jar nor the cookies, even with a jar around.
        let other = root.appendingPathComponent("src/no-jar")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("""
        { "id": "nojar", "name": "Undeclared", "version": "1.0.0", "type": "task",
          "engine": { "env": "js", "entry": "engine.js", "accepts": { "urls": ["*://other.example.test/*"] },
                      "permissions": { "network": ["member.example.test"] } } }
        """.utf8).write(to: other.appendingPathComponent("plugin.json"))
        try Data("""
        indium.engine.onAdd(async () => {
          const errors = [];
          try { await indium.jar.has('member.example.test', 'sid'); } catch (e) { errors.push('jar'); }
          try { await fetch('https://member.example.test/api/me', { credentials: 'jar' }); } catch (e) { errors.push('fetch'); }
          throw new MessageError(errors.join(','));
        });
        """.utf8).write(to: other.appendingPathComponent("engine.js"))
        try run(try registry.install(from: other, namespace: "local"))
        let before = StubTransport.requests.count
        do {
            _ = try await resolve("https://other.example.test/x")
            XCTFail("expected the plugin's message")
        } catch {
            XCTAssertEqual(error.localizedDescription, "jar,fetch")
        }
        XCTAssertEqual(StubTransport.requests.count, before, "nothing was sent")
    }

    // MARK: Helpers

    private func copyFixture(_ name: String) throws -> URL {
        let dir = root.appendingPathComponent("src").appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: GopeedEventTests.fixtures.appendingPathComponent(name), to: dir)
        return dir
    }

    private func context(_ plugin: InstalledPlugin) -> PluginScriptContext {
        PluginScriptContext(plugin: plugin, settings: registry.settingValues(for: plugin.id),
                            storage: registry.storage(for: plugin.id), transport: StubTransport(), logger: logs.logger,
                            cookieJar: jar, cookieSnapshots: CookieSnapshots(directory: root.appendingPathComponent("signins")))
    }

    private func gopeedHost(_ plugin: InstalledPlugin, hosts: [String]) -> GopeedExtensionHost? {
        guard let manifest = GopeedManifest(converted: plugin.manifest) else { return nil }
        return GopeedExtensionHost(directory: plugin.directory, manifest: manifest,
                                   settingOverrides: registry.settingValues(for: plugin.id).mapValues(\.any),
                                   storage: registry.storage(for: plugin.id),
                                   network: NetworkPolicy(allowedHosts: hosts.map { HostPattern($0) }),
                                   logger: logs.logger, hostVersion: "0.4.0-test", transport: StubTransport(),
                                   blobs: blobs, media: RecordingMedia(), plugin: plugin)
    }

    /// The engine of a plugin, as the app registers it.
    private func run(_ plugin: InstalledPlugin) throws {
        let engine = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
    }

    private func resolve(_ address: String) async throws -> EnginePlan {
        try await coordinator.workOut(EngineOffer(TaskRequest(url: URL(string: address)!)))
    }

    private func setUpGopeed(hosts: [String]) {
        let engine = GopeedEngine(store: store, blobs: blobs) { [unowned self] in
            self.registry.gopeedExtensions.compactMap { self.gopeedHost($0, hosts: hosts) }
        }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: .gopeed(registry.gopeedExtensions))
        coordinator.register(ContentEngine(store: store, layout: layout))
    }

    private func finished(_ id: UUID) async throws -> DownloadTask {
        try await waitUntil("task finishes") {
            guard let task = self.store.task(id) else { return true }
            return task.entries.allSatisfy { [.completed, .failed].contains($0.state) }
        }
        return try XCTUnwrap(store.task(id))
    }

    private func waitUntil(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

final class MemorySecrets: SecretStore, @unchecked Sendable {
    var values: [String: String] = [:]
    func secret(_ key: String) -> String? { values[key] }
    func setSecret(_ key: String, _ value: String?) { values[key] = value }
}
