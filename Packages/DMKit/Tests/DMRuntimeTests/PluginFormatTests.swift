import DMCore
@testable import DMRuntime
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
        coordinator.transfers = HTTPTransferService(ledger: TransferLedger(fileURL: nil), transport: StubTransport(),
                                                    stagingDir: layout.stagingDir)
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
        XCTAssertEqual(manifest.accepts?.urls, ["*://files.example.test/page/*"])
        XCTAssertEqual(manifest.operation?.modules, ["gopeed"])
        XCTAssertEqual(manifest.engine?.modules, ["gopeed"])
        XCTAssertEqual(manifest.engine?.permissions.transfers, true)
        XCTAssertEqual(manifest.engine?.permissions.storage, true)
        XCTAssertNil(manifest.engine?.accepts, "its task scripts match by label only")
        XCTAssertEqual(manifest.gopeed?.identity, "fixtures@task-events")
        XCTAssertEqual(manifest.gopeed?.scripts.map(\.event), ["onResolve", "onStart", "onError", "onDone"])
        XCTAssertEqual(manifest.permissions.network, [HostPattern("*")], "no market record: full build only")
    }

    func testMarketRecordGivesReviewedPermissionsAndSecrets() throws {
        let dir = try copyFixture("settings-storage")
        let record = """
        { "id": "settings", "compat": "gopeed@2", "permissions": { "network": ["api.example.test"] },
          "settings": [ { "name": "token", "type": "secret" } ], "unsupported": ["自己設代理"] }
        """
        try Data(record.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        let manifest = try PluginManifest.load(from: dir)
        XCTAssertEqual(manifest.id, "settings")
        XCTAssertEqual(manifest.operation?.permissions.network, [HostPattern("api.example.test")])
        XCTAssertEqual(manifest.settings?.first { $0.name == "token" }?.kind, .secret)
        XCTAssertEqual(manifest.unsupported, ["自己設代理"])
    }

    func testDeclaredFieldKinds() throws {
        let json = """
        { "id": "f", "name": "f", "version": "1", "type": "task",
          "settings": [ { "name": "q", "title": "畫質", "type": "string", "options": [ { "label": "高", "value": "hi" } ] },
                        { "name": "k", "title": "金鑰", "type": "secret", "required": true },
                        { "name": "a", "title": "帳號", "type": "account", "account": "site" } ],
          "taskOptions": [ { "name": "stop", "title": "停止做種", "type": "action" } ],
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
        registry.setSetting("token", value: .string("s3cret"), for: plugin.id)
        XCTAssertEqual(registry.settingValues(for: plugin.id)["token"], .string("s3cret"))
        XCTAssertTrue(registry.missingSettings(for: plugin.id).isEmpty)
        let file = layout.pluginStateDir.appendingPathComponent("local__needs/settings.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "a secret is not written with the settings")
        registry.setEnabled(plugin.id, false)
        XCTAssertTrue(registry.enabledPlugins.isEmpty)
        try registry.uninstall(plugin.id)
        XCTAssertNil(secrets.values["plugin:local/needs:token"])
    }

    func testPluginEnginesInEngineSelection() throws {
        let plugin = try registry.install(from: try copyFixture("task-events"), namespace: "local")
        var declaration = try XCTUnwrap(EngineDeclaration.plugin(plugin))
        declaration.patterns = ["*://files.example.test/direct/*"]
        let selector = EngineSelector(declarations: EngineDeclaration.builtins + [declaration])
        let page = TaskRequest(url: URL(string: "https://files.example.test/direct/1")!)
        let other = TaskRequest(url: URL(string: "https://elsewhere.test/a.bin")!)
        XCTAssertEqual(try selector.select(.auto, for: [page]), .chosen(plugin.engineRef!), "a pattern beats the scheme")
        XCTAssertEqual(try selector.select(.auto, for: [other]), .chosen(.http))
        XCTAssertEqual(try selector.select(.ask, for: [other]), .ask([.http]), "not offered for any link")
        XCTAssertEqual(try selector.select(.named(plugin.id), for: [other]), .chosen(plugin.engineRef!),
                       "its own resolved tasks can name it")
    }

    // MARK: Converted Gopeed extensions

    func testGopeedTaskRunsOnStartTransferOnErrorContinueAndOnDone() async throws {
        StubTransport.stubJSON("https://api.example.test/link?id=a", #"{"url":"https://cdn.example.test/a?sig=expired"}"#)
        StubTransport.stub("https://cdn.example.test/a?sig=expired", .init(status: 403, body: Data("no".utf8)))
        StubTransport.stub("https://cdn.example.test/a?sig=fresh", .init(body: Data("payload".utf8)))
        let plugin = try registry.install(from: try copyFixture("task-events"), namespace: "local")
        let operations = setUpGopeed(plugin, hosts: ["api.example.test", "cdn.example.test"])

        let ids = try await add("https://files.example.test/page/1", operations)
        let task = try await finished(ids[0])
        XCTAssertEqual(task.engine.id, plugin.id)
        XCTAssertEqual(task.entries[0].state, .completed, task.entries[0].error ?? "")
        XCTAssertEqual(task.entries[0].request.url.absoluteString, "https://cdn.example.test/a?sig=fresh", "onError renewed it")
        XCTAssertEqual(task.entries[0].request.labels["started"], "1", "continue() transfers again without onStart")
        let saved = layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(task.entries[0].savedPath))
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "payload")
        try await waitUntil("onDone ran") { self.registry.storage(for: plugin.id).get("done") != nil }
        XCTAssertEqual(registry.storage(for: plugin.id).get("done"), "https://cdn.example.test/a?sig=fresh")
        XCTAssertEqual(StubTransport.requests.filter { $0.url.host == "cdn.example.test" }.last?.headers["x-token"], "renewed")
    }

    func testGopeedBlobsAreProducedByTheTasksOwnEngine() async throws {
        try GopeedEventTests.stubMedia()
        let plugin = try registry.install(from: try copyFixture("blob-merge"), namespace: "local")
        let operations = setUpGopeed(plugin, hosts: ["media.example.test"])

        let ids = try await add("https://media.example.test/watch/1", operations)
        XCTAssertEqual(ids.count, 3)
        var saved: [String] = []
        for id in ids {
            let task = try await finished(id)
            XCTAssertEqual(task.engine.id, plugin.id)
            XCTAssertEqual(task.entries[0].state, .completed, "\(task.title): \(task.entries[0].error ?? "")")
            saved.append(task.entries[0].savedPath ?? "")
        }
        XCTAssertEqual(saved.sorted(), ["pack/factory.mp4", "pack/note.txt", "pack/video.mp4"])
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("pack/note.txt"), encoding: .utf8),
                       "hello world")
        XCTAssertEqual(store.tasks.first { $0.entries[0].savedPath == "pack/video.mp4" }?.entries[0].request.labels["refreshed"],
                       "1", "onStart made a fresh blob before the merge")
    }

    func testWaitingForATransferNeedsNoForeground() async throws {
        StubTransport.stubJSON("https://api.example.test/link?id=a", #"{"url":"https://cdn.example.test/a?sig=fresh"}"#)
        StubTransport.stub("https://cdn.example.test/a?sig=fresh", .init(body: Data("payload".utf8), delay: 1))
        let plugin = try registry.install(from: try copyFixture("task-events"), namespace: "local")
        let operations = setUpGopeed(plugin, hosts: ["api.example.test", "cdn.example.test"])
        let ids = try await add("https://files.example.test/page/1", operations)
        try await waitUntil("transfer started") { self.store.task(ids[0])?.engineState?["transfer"] != nil }
        XCTAssertTrue(coordinator.foregroundOnlyWork.isEmpty, "no permit is held for a transfer")
        coordinator.appDidEnterBackground()
        XCTAssertEqual(store.task(ids[0])?.entries[0].state, .downloading)
        let task = try await finished(ids[0])
        XCTAssertEqual(task.entries[0].state, .completed)
    }

    // MARK: Native plugins

    func testNativePluginResolvesAndItsEngineTransfersAndWritesFiles() async throws {
        StubTransport.stub("https://files.example.test/data.bin", .init(body: Data("binary".utf8)))
        let dir = root.appendingPathComponent("src/native")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "native", "name": "原生", "version": "1.0.0", "type": "task",
          "accepts": { "urls": ["*://native.example.test/*"] },
          "operation": { "env": "js", "entry": "operation.js", "permissions": { "network": ["native.example.test"], "tasks": true } },
          "engine": { "env": "js", "entry": "engine.js", "permissions": { "transfers": true, "storage": true } },
          "settings": [ { "name": "greeting", "title": "問候", "type": "string", "value": "hi" } ] }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        indium.operation.onResolve(async (input, options) => {
          if (input.endsWith('/bad')) throw new MessageError('這個連結不行');
          return { name: 'bundle', tasks: [
            { name: 'data.bin', request: 'https://files.example.test/data.bin', engine: 'self' },
            { name: 'note.txt', request: { url: 'https://files.example.test/data.bin' }, engine: 'self',
              options: { text: indium.settings.greeting + ' ' + input } },
          ] };
        });
        """.utf8).write(to: dir.appendingPathComponent("operation.js"))
        try Data("""
        indium.engine.onStart(async (start) => {
          const req = start.descriptor.requests[0];
          if (start.descriptor.name === 'note.txt') {
            indium.fs.writeText('note.txt', start.descriptor.options.text);
            indium.files([{ path: 'note.txt', size: 3, received: 3 }]);
            indium.state('completed');
            return;
          }
          const id = await indium.transfer({ request: req, file: 'data.bin' });
          indium.save({ id });
          indium.storage.set('started', id);
        });
        indium.engine.onTransfer(async (event) => {
          if (event.type === 'finished') indium.state('completed');
          if (event.type === 'failed') indium.state({ failed: event.message });
        });
        """.utf8).write(to: dir.appendingPathComponent("engine.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        let operations = PluginOperations(registry: registry, gopeedHost: { _ in nil }, context: { self.context($0) })
        let engine = ScriptEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))

        do {
            _ = try await add("https://native.example.test/bad", operations)
            XCTFail("expected the plugin's message")
        } catch let error as UserFacingError {
            XCTAssertEqual(error.message, "這個連結不行")
        }

        let ids = try await add("https://native.example.test/page", operations)
        XCTAssertEqual(ids.count, 2)
        for id in ids {
            let task = try await finished(id)
            XCTAssertEqual(task.engine.id, plugin.id)
            XCTAssertEqual(task.entries[0].state, .completed, task.entries[0].error ?? "")
        }
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("bundle/data.bin"), encoding: .utf8), "binary")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("bundle/note.txt"), encoding: .utf8),
                       "hi https://native.example.test/page")
        XCTAssertNotNil(registry.storage(for: plugin.id).get("started"))
    }

    func testResolveAsksForALoginAndAnEngineWaitsForOne() async throws {
        let dir = root.appendingPathComponent("src/member")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "member", "name": "會員站", "version": "1.0.0", "type": "task",
          "accepts": { "urls": ["*://member.example.test/*"] },
          "operation": { "env": "js", "entry": "operation.js", "permissions": { "tasks": true } },
          "engine": { "env": "js", "entry": "engine.js", "permissions": { "storage": true } },
          "settings": [ { "name": "login", "title": "帳號", "type": "account", "account": "site", "required": true } ],
          "accounts": [ { "id": "site", "type": "web", "start": "https://member.example.test/login", "doneWhenCookie": "sid" } ] }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        indium.operation.onResolve(async (input) => {
          if (input.endsWith('/thrown')) throw indium.needsLogin('site');
          if (input.endsWith('/settings')) return indium.needsSettings('先填好 API key');
          if (input.endsWith('/login')) return indium.needsLogin();
          return { tasks: [ { name: 'paid.txt', request: input, engine: 'self' } ] };
        });
        """.utf8).write(to: dir.appendingPathComponent("operation.js"))
        try Data("""
        indium.engine.onStart(async () => {
          const runs = Number(indium.storage.get('runs') || '0') + 1;
          indium.storage.set('runs', String(runs));
          if (runs === 1) { indium.state({ needsLogin: 'site', message: '會員登入過期' }); return; }
          indium.fs.writeText('paid.txt', 'members only');
          indium.files([{ path: 'paid.txt', size: 12, received: 12 }]);
          indium.state('completed');
        });
        """.utf8).write(to: dir.appendingPathComponent("engine.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        let operations = PluginOperations(registry: registry, gopeedHost: { _ in nil }, context: { self.context($0) })
        let engine = ScriptEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))

        for (path, kind, message) in [("thrown", PluginNeedsUser.Kind.login("site"), nil),
                                      ("login", .login(nil), nil),
                                      ("settings", .settings, "先填好 API key")] as [(String, PluginNeedsUser.Kind, String?)] {
            do {
                _ = try await operations.resolve(TaskRequest(url: URL(string: "https://member.example.test/\(path)")!))
                XCTFail("expected \(path) to need the user")
            } catch let error as PluginNeedsUser {
                XCTAssertEqual(error.pluginID, plugin.id)
                XCTAssertEqual(error.kind, kind, path)
                XCTAssertEqual(error.message, message)
            }
        }

        let ids = try await add("https://member.example.test/post/1", operations)
        let id = try XCTUnwrap(ids.first)
        try await waitUntil("the engine asks for a login") { self.store.task(id)?.needsLogin != nil }
        XCTAssertEqual(store.task(id)?.needsLogin, "site")
        XCTAssertEqual(store.task(id)?.state, .needsUser)
        XCTAssertEqual(store.task(id)?.entries.first?.error, "會員登入過期")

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
        { "id": "memberjar", "name": "會員站", "version": "1.0.0", "type": "task",
          "accepts": { "urls": ["*://member.example.test/*"] },
          "operation": { "env": "js", "entry": "operation.js",
                         "permissions": { "tasks": true, "network": ["member.example.test"], "cookies": "managed" } } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        indium.operation.onResolve(async (input) => {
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
          return { tasks: [ { name: [hidden, refused, cleared, back, names].join('-') + '.bin',
                              request: { url: 'https://member.example.test/file.bin', cookies: 'jar' } } ] };
        });
        """.utf8).write(to: dir.appendingPathComponent("operation.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        let operations = PluginOperations(registry: registry, gopeedHost: { _ in nil }, context: { self.context($0) })

        let ids = try await add("https://member.example.test/post/1", operations)
        let id = try XCTUnwrap(ids.first)
        let task = try await finished(id)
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
        _ = plugin

        // A plugin without permissions.cookies gets neither the jar nor the cookies, even with a jar around.
        let other = root.appendingPathComponent("src/no-jar")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("""
        { "id": "nojar", "name": "沒宣告", "version": "1.0.0", "type": "task",
          "accepts": { "urls": ["*://other.example.test/*"] },
          "operation": { "env": "js", "entry": "operation.js",
                         "permissions": { "tasks": true, "network": ["member.example.test"] } } }
        """.utf8).write(to: other.appendingPathComponent("plugin.json"))
        try Data("""
        indium.operation.onResolve(async () => {
          const errors = [];
          try { await indium.jar.has('member.example.test', 'sid'); } catch (e) { errors.push('jar'); }
          try { await fetch('https://member.example.test/api/me', { credentials: 'jar' }); } catch (e) { errors.push('fetch'); }
          throw new MessageError(errors.join(','));
        });
        """.utf8).write(to: other.appendingPathComponent("operation.js"))
        _ = try registry.install(from: other, namespace: "local")
        let before = StubTransport.requests.count
        do {
            _ = try await operations.resolve(TaskRequest(url: URL(string: "https://other.example.test/x")!))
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
                                   blobs: blobs, muxer: RecordingMuxer())
    }

    private func setUpGopeed(_ plugin: InstalledPlugin, hosts: [String]) -> PluginOperations {
        let engine = GopeedEngine(ref: plugin.engineRef!, store: store, blobs: blobs) { [unowned self] in
            self.gopeedHost(plugin, hosts: hosts)
        }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: EngineDeclaration.plugin(plugin)!)
        return PluginOperations(registry: registry, gopeedHost: { [unowned self] in self.gopeedHost($0, hosts: hosts) },
                                context: { [unowned self] in self.context($0) })
    }

    /// As AppModel.addURL: resolve, then a task per file on the engine the plugin named (or the best one).
    private func add(_ url: String, _ operations: PluginOperations) async throws -> [UUID] {
        let request = TaskRequest(url: URL(string: url)!)
        let resolved = try await operations.resolve(request)
        let resolution = try XCTUnwrap(resolved)
        let files = resolution.resource.files
        let batch = try TaskBatch.from(resolution.resource, source: TaskSource(pluginID: resolution.plugin.id, originURL: request.url), fallbackTitle: "x") { file in
            let index = files.firstIndex(of: file) ?? 0
            let choice: EngineChoice = resolution.engine(for: index).map { .named($0) } ?? .auto
            guard case .chosen(let ref) = try self.coordinator.select(choice, for: [file.request]) else {
                throw EngineSelectionError.noEngine
            }
            return ref
        }
        var tasks = batch.tasks
        for i in tasks.indices {
            let index = files.firstIndex { $0.name == tasks[i].entries.first?.name } ?? i
            if let options = resolution.options[index] { tasks[i].descriptor?.options = options }
        }
        coordinator.add(TaskBatch(group: batch.group, tasks: tasks))
        return tasks.map(\.id)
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
