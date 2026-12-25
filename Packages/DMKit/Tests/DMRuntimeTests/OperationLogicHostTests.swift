import DMCore
import DMTestSupport
@testable import DMRuntime
import Foundation
import XCTest

/// The operation logic behind a plugin's pages (plan section 6, the HTTP-shaped interface) and
/// `indium.tasks.create` / `mine` (plan section 7).
@MainActor
final class OperationLogicHostTests: XCTestCase {
    private var root: URL!
    private var registry: PluginRegistry!
    private let logs = LogCollector()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("operation-host-\(UUID().uuidString)")
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func install(_ id: String, tasks: Bool, browser: Bool = false, script: String) throws -> InstalledPlugin {
        let dir = root.appendingPathComponent("src/\(id)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "\(id)", "name": "\(id)", "version": "1.0.0", "type": "task",
          "operation": { "env": "js", "entry": "operation.js", "permissions": { "tasks": \(tasks), "storage": true }\(browser ? ", \"browser\": { \"title\": \"b\" }" : "") } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data(script.utf8).write(to: dir.appendingPathComponent("operation.js"))
        return try registry.install(from: dir, namespace: "local")
    }

    private func host() -> OperationLogicHost {
        OperationLogicHost { plugin in
            PluginScriptContext(plugin: plugin, settings: [:], storage: self.registry.storage(for: plugin.id),
                                transport: StubTransport(), logger: self.logs.logger)
        }
    }

    private func json(_ response: PluginHTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    func testTheCodeKnowsWhatTheUserReads() async throws {
        let script = "indium.operation.onRequest(async () => ({ languages: indium.languages, language: indium.language, hi: indium.texts.Hi ?? null, frozen: Object.isFrozen(indium.languages) && Object.isFrozen(indium.texts) }));"
        var plugin = try install("reader", tasks: false, script: script)
        plugin.languages = ["ja-JP", "en"]
        var got = try json(await host().request(plugin, PluginHTTPRequest(path: "/api/x")))
        XCTAssertEqual(got["languages"] as? [String], ["ja-JP", "en"])
        XCTAssertTrue(got["language"] is NSNull, "nobody said what plugin.json is in")
        XCTAssertEqual(got["frozen"] as? Bool, true)

        XCTAssertTrue(got["hi"] is NSNull)
        var texts = PluginTexts(name: "Reader")
        texts.texts = ["Hi": "Hello"]
        plugin.manifest.locales = ["en": texts]
        plugin.manifest = plugin.manifest.localized(for: plugin.languages)
        got = try json(await host().request(plugin, PluginHTTPRequest(path: "/api/x")))
        XCTAssertEqual(got["language"] as? String, "en")
        XCTAssertEqual(got["hi"] as? String, "Hello")
    }

    func testPagesTalkToOneOperationLogicThatKeepsItsState() async throws {
        let plugin = try install("api", tasks: false, script: """
        let count = 0;
        indium.operation.onRequest(async (req) => {
          if (req.path === '/api/count') { count += 1; return { count, method: req.method, query: req.query } }
          if (req.path === '/api/echo') return { status: 201, headers: { 'X-Kind': 'echo' }, body: req.json() };
          if (req.path === '/api/text') return { headers: { 'content-type': 'text/plain' }, body: 'hello ' + req.headers['x-name'] };
          if (req.path === '/api/bytes') return { bodyBase64: 'AAEC' };
          if (req.path === '/api/fail') throw new Error('boom');
          return { status: 404, body: { error: 'no such path' } };
        });
        """)
        let host = host()
        _ = host.hold(plugin) // a page is open
        var first = try json(await host.request(plugin, PluginHTTPRequest(path: "/api/count", query: "a=1")))
        XCTAssertEqual(first["count"] as? Int, 1)
        XCTAssertEqual(first["method"] as? String, "GET")
        XCTAssertEqual(first["query"] as? String, "a=1")
        first = try json(await host.request(plugin, PluginHTTPRequest(path: "/api/count")))
        XCTAssertEqual(first["count"] as? Int, 2, "the same runtime answers every request")

        let echo = await host.request(plugin, PluginHTTPRequest(method: "post", path: "/api/echo",
                                                                headers: ["Content-Type": "application/json"],
                                                                body: Data(#"{"a":[1,2]}"#.utf8)))
        XCTAssertEqual(echo.status, 201)
        XCTAssertEqual(echo.headers["x-kind"], "echo")
        XCTAssertEqual(echo.headers["content-type"], "application/json; charset=utf-8")
        XCTAssertEqual(try json(echo)["a"] as? [Int], [1, 2])

        let text = await host.request(plugin, PluginHTTPRequest(path: "/api/text", headers: ["X-Name": "page"]))
        XCTAssertEqual(String(data: text.body, encoding: .utf8), "hello page")
        XCTAssertEqual(text.headers["content-type"], "text/plain")
        let r1 = await host.request(plugin, PluginHTTPRequest(path: "/api/bytes"))
        XCTAssertEqual(r1.body, Data([0, 1, 2]))

        let failed = await host.request(plugin, PluginHTTPRequest(path: "/api/fail"))
        XCTAssertEqual(failed.status, 500)
        XCTAssertEqual(try json(failed)["error"] as? String, "boom")
        let r2 = await host.request(plugin, PluginHTTPRequest(path: "/api/other"))
        XCTAssertEqual(r2.status, 404)

        // Concurrent requests all get their answer.
        let results = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<5 { group.addTask { await host.request(plugin, PluginHTTPRequest(path: "/api/count")).status } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(results, Array(repeating: 200, count: 5))
        let r3 = await host.request(plugin, PluginHTTPRequest(path: "/api/count"))
        XCTAssertEqual(try json(r3)["count"] as? Int, 8)

        // Stopped (or idle), it starts again from scratch.
        XCTAssertTrue(host.isRunning(plugin.id))
        host.stop(plugin.id)
        XCTAssertFalse(host.isRunning(plugin.id))
        let r4 = await host.request(plugin, PluginHTTPRequest(path: "/api/count"))
        XCTAssertEqual(try json(r4)["count"] as? Int, 1)
    }

    /// It is there from the first thing that needs it to the last (2026-12-25): a page, a tab, a question, a request.
    func testAnInterfaceIsThereAsLongAsSomethingNeedsIt() async throws {
        let plugin = try install("used", tasks: true, script: """
        let count = 0;
        indium.operation.onRequest(async (req) => {
          if (req.path === '/api/slow') await new Promise((resolve) => setTimeout(resolve, 150));
          if (req.path === '/api/make') await indium.tasks.create({ files: ['https://site.test/a'] });
          return { count: ++count };
        });
        """)
        let host = host()
        func ended() async -> Bool {
            for _ in 0..<100 where host.isRunning(plugin.id) { try? await Task.sleep(nanoseconds: 5_000_000) }
            return !host.isRunning(plugin.id)
        }
        func count(_ path: String = "/api/x") async throws -> Int? { try json(await host.request(plugin, PluginHTTPRequest(path: path)))["count"] as? Int }
        // Nothing is open: it is there for one request.
        var answer = try await count()
        XCTAssertEqual(answer, 1)
        var isOver = await ended()
        XCTAssertTrue(isOver)
        // A page opens, and starts it; a second one keeps it when the first closes.
        let page = try XCTUnwrap(host.hold(plugin)), tab = try XCTUnwrap(host.hold(plugin))
        for _ in 0..<100 where !host.isRunning(plugin.id) { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(host.isRunning(plugin.id))
        answer = try await count()
        XCTAssertEqual(answer, 1)
        page.end()
        page.end()
        try await Task.sleep(nanoseconds: 50_000_000)
        answer = try await count()
        XCTAssertEqual(answer, 2)
        // The last one closes while it still answers: it ends after that.
        async let slow = count("/api/slow")
        try await Task.sleep(nanoseconds: 50_000_000)
        tab.end()
        answer = try await slow
        XCTAssertEqual(answer, 3)
        isOver = await ended()
        XCTAssertTrue(isOver)
        // The user is asked: as long as they like.
        var agree: CheckedContinuation<Void, Never>?
        host.create = { _ in
            await withCheckedContinuation { agree = $0 }
            return .null
        }
        async let made = count("/api/make")
        for _ in 0..<100 where agree == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(host.isRunning(plugin.id))
        agree?.resume()
        answer = try await made
        XCTAssertEqual(answer, 1)
        isOver = await ended()
        XCTAssertTrue(isOver)
    }

    func testNoHandlerOrBrokenScriptAnswersWithAnError() async throws {
        let quiet = try install("quiet", tasks: false, script: "// nothing registered")
        let r6 = await host().request(quiet, PluginHTTPRequest(path: "/api/x"))
        XCTAssertEqual(r6.status, 404)
        let broken = try install("broken", tasks: false, script: "this is not javascript")
        let host = host()
        let r7 = await host.request(broken, PluginHTTPRequest(path: "/api/x"))
        XCTAssertEqual(r7.status, 500)
        XCTAssertFalse(host.isRunning(broken.id), "a script that fails to load is not kept")
    }

    func testCreateAndMine() async throws {
        let plugin = try install("proposer", tasks: true, script: """
        indium.operation.onRequest(async (req) => {
          if (req.path === '/api/add') return { task: await indium.tasks.create({
            name: 'Album', engine: req.query || undefined, origin: 'https://site.test/album', options: { quality: 'high' },
            files: [ { name: 'a.jpg', request: 'https://site.test/a.jpg' },
                     { name: 'b.jpg', path: 'sub', request: { url: '/b.jpg', headers: { Referer: 'https://site.test/' }, cookies: 'jar' } } ] }) };
          if (req.path === '/api/one') return { task: await indium.tasks.create({ files: ['https://site.test/a.jpg'] }) };
          if (req.path === '/api/two') return { task: await indium.tasks.create({ folder: false, files: ['https://site.test/a', 'https://site.test/b'] }) };
          if (req.path === '/api/mine') return indium.tasks.mine();
        });
        """)
        let host = host()
        var proposals: [PluginTaskProposal] = []
        let added = UUID()
        host.create = { proposal in
            proposals.append(proposal)
            return proposal.engine == nil ? .object(["id": .string(added.uuidString), "managed": .bool(false)]) : .null
        }
        host.mine = { plugin in
            [PluginTaskSummary(id: added.uuidString, title: "Album (\(plugin.id))", state: "downloading", received: 5, expected: 10, engine: "builtin/http")]
        }

        let auto = try json(await host.request(plugin, PluginHTTPRequest(path: "/api/add")))
        XCTAssertEqual((auto["task"] as? [String: Any])?["id"] as? String, added.uuidString)
        let proposal = try XCTUnwrap(proposals.first)
        XCTAssertNil(proposal.engine)
        XCTAssertTrue(proposal.folder, "several files are a folder")
        XCTAssertEqual(proposal.origin, URL(string: "https://site.test/album"))
        XCTAssertEqual(proposal.name, "Album")
        XCTAssertEqual(proposal.files.map(\.name), ["a.jpg", "b.jpg"])
        XCTAssertEqual(proposal.files[1].request.url.absoluteString, "https://site.test/b.jpg",
                       "relative URLs resolve against the origin")
        XCTAssertEqual(proposal.files[1].request.cookies, TaskRequest.jar)
        XCTAssertEqual(proposal.files[1].request.headers["Referer"], "https://site.test/")
        XCTAssertEqual(proposal.options, ["quality": .string("high")])

        let named = try json(await host.request(plugin, PluginHTTPRequest(path: "/api/add", query: "builtin/http")))
        XCTAssertTrue(named["task"] is NSNull, "cancelled")
        XCTAssertEqual(proposals.last?.engine, "builtin/http")
        _ = await host.request(plugin, PluginHTTPRequest(path: "/api/add", query: "auto"))
        XCTAssertNil(try XCTUnwrap(proposals.last).engine)
        _ = await host.request(plugin, PluginHTTPRequest(path: "/api/one"))
        XCTAssertEqual(proposals.last?.folder, false, "one file is a file")
        let asked = proposals.count
        let two = await host.request(plugin, PluginHTTPRequest(path: "/api/two"))
        XCTAssertEqual(two.status, 500)
        XCTAssertEqual(proposals.count, asked, "two files cannot be one file: the user is not asked")

        let mineResponse = await host.request(plugin, PluginHTTPRequest(path: "/api/mine"))
        let mine = try XCTUnwrap(JSONSerialization.jsonObject(with: mineResponse.body) as? [[String: Any]])
        XCTAssertEqual(mine.first?["title"] as? String, "Album (\(plugin.id))")
        XCTAssertEqual(mine.first?["expected"] as? Int, 10)
    }

    /// `indium.on('task')`: state changes of the plugin's own tasks, for a runtime that runs anyway.
    func testAPluginHearsItsTasksChangeState() async throws {
        let plugin = try install("watcher", tasks: true, script: """
        const seen = [];
        indium.on('task', (e) => { seen.push(e.task.title + ':' + e.task.state + ':' + e.task.received + '/' + e.task.expected); });
        indium.operation.onRequest(async (req) => seen);
        """)
        let host = host()
        let request = TaskRequest(url: URL(string: "https://a.test/1")!)
        var mine = DownloadTask(title: "mine", kind: .file, engine: .http, source: TaskSource(pluginID: plugin.id),
                                entries: [TaskEntry(name: "1", request: request, expectedBytes: 10)])
        var other = DownloadTask(title: "other", kind: .file, engine: .http, source: TaskSource(pluginID: "local/x"),
                                 entries: [TaskEntry(name: "2", request: request)])
        let store = TaskStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("events-\(UUID().uuidString)/tasks.json"))
        store.add(mine)
        store.add(other)
        let events = PluginTaskEvents(store: store) { id, payload in host.notify(id, "task", payload) }
        store.onTaskChange = { events.changed($0) }
        mine.entries[0].state = .downloading
        store.update(mine.id) { $0 = mine } // nothing runs: not started for it
        func seen() async throws -> [String] {
            let response = await host.request(plugin, PluginHTTPRequest(path: "/api/seen"))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String])
        }
        var got = try await seen()
        XCTAssertEqual(got, [])
        mine.entries[0].receivedBytes = 5
        store.update(mine.id) { $0 = mine } // progress only
        mine.entries[0].receivedBytes = 10
        mine.entries[0].state = .completed
        store.update(mine.id) { $0 = mine }
        other.entries[0].state = .failed
        store.update(other.id) { $0 = other }
        store.remove(mine.id)
        got = try await seen()
        XCTAssertEqual(got, ["mine:completed:10/10", "mine:removed:10/10"])

        // A folder task is one, whatever its files do.
        let files = ["1", "2"].map { ResolvedFile(name: $0, size: 10, request: TaskRequest(url: URL(string: "https://a.test/\($0)")!)) }
        var pack = DownloadTask.made(of: files, named: "pack", source: TaskSource(pluginID: plugin.id))
        store.add(pack)
        for i in [0, 1] { pack.entries[i].state = .downloading }
        store.update(pack.id) { $0 = pack }
        for i in [0, 1] {
            (pack.entries[i].state, pack.entries[i].receivedBytes) = (.completed, 10)
            store.update(pack.id) { $0 = pack }
        }
        store.remove(pack.id)
        got = Array(try await seen().dropFirst(2))
        XCTAssertEqual(got, ["pack:downloading:0/20", "pack:completed:20/20", "pack:removed:20/20"])
    }

    /// `tasks.create` (plan section 7): the window for one folder task, the plugin's handle, and the
    /// answer handed to the next runtime when this one was ended while the window was open.
    func testCreateAnswersWithAHandleOrLaterWithOnAnswer() async throws {
        let plugin = try install("creator", tasks: true, script: """
        indium.tasks.onAnswer((request, task) => { indium.storage.set('late', request + ':' + (task ? task.id : 'null')); });
        indium.operation.onRequest(async (req) => {
          if (req.path === '/api/late') return { late: indium.storage.get('late') };
          const task = await indium.tasks.create({ name: 'Feed', folder: true, request: 'r1', files: [ { url: 'https://site.test/1.mp3', name: '1.mp3' } ] });
          if (!task) return { cancelled: true };
          if (req.path === '/api/add') return { id: task.id, managed: task.managed, more: await task.add([{ url: 'https://site.test/2.mp3' }]) };
          return { id: task.id, managed: task.managed, again: await indium.tasks.handle(task.id) };
        });
        """)
        let host = host()
        let made = UUID()
        var folders: [Bool] = []
        var answer: JSHostValue = .object(["id": .string(made.uuidString), "managed": .bool(false)])
        var during: (() -> Void)?
        host.create = { proposal in
            folders.append(proposal.folder)
            XCTAssertEqual(proposal.name, "Feed")
            XCTAssertEqual(proposal.files.map(\.name), ["1.mp3"])
            XCTAssertTrue(host.isWaitingForUser(plugin.id), "waiting for the user does not count as idle")
            during?()
            return answer
        }
        var handled: [String] = []
        host.handle = { _, action, id, _ in
            handled.append(action)
            XCTAssertEqual(id, made)
            return action == "handle" ? .null : .array([.string("x")])
        }

        // Not a daemon: only the id, no handle.
        let plain = try json(await host.request(plugin, PluginHTTPRequest(path: "/api/create")))
        XCTAssertEqual(plain["id"] as? String, made.uuidString)
        XCTAssertEqual(plain["managed"] as? Bool, false)
        XCTAssertTrue(plain["again"] is NSNull)
        XCTAssertEqual(folders, [true])
        XCTAssertFalse(host.isWaitingForUser(plugin.id))

        answer = .object(["id": .string(made.uuidString), "managed": .bool(true)])
        let managed = try json(await host.request(plugin, PluginHTTPRequest(path: "/api/add")))
        XCTAssertEqual(managed["managed"] as? Bool, true)
        XCTAssertEqual(managed["more"] as? [String], ["x"])
        XCTAssertEqual(handled, ["handle", "add"])

        answer = .null
        let cancelled = try json(await host.request(plugin, PluginHTTPRequest(path: "/api/create")))
        XCTAssertEqual(cancelled["cancelled"] as? Bool, true)

        // The runtime is ended while the window is open: the next one gets the answer.
        answer = .object(["id": .string(made.uuidString), "managed": .bool(true)])
        during = { host.stop(plugin.id) }
        let cut = await host.request(plugin, PluginHTTPRequest(path: "/api/create"))
        XCTAssertEqual(cut.status, 500, "nobody left to answer")
        during = nil
        let late = try json(await host.request(plugin, PluginHTTPRequest(path: "/api/late")))
        XCTAssertEqual(late["late"] as? String, "r1:\(made.uuidString)")
        XCTAssertTrue(host.takeAnswers(plugin.id).isEmpty, "given once")
    }

    func testCreatingNeedsTheTasksPermission() async throws {
        let plugin = try install("nope", tasks: false, script: """
        indium.operation.onRequest(() => indium.tasks.create({ files: ['https://site.test/a'] }));
        """)
        let host = host()
        host.create = { _ in XCTFail("must not be asked"); return .null }
        let response = await host.request(plugin, PluginHTTPRequest(path: "/api/add"))
        XCTAssertEqual(response.status, 500)
        XCTAssertTrue((try json(response)["error"] as? String ?? "").contains("permissions.tasks"), String(data: response.body, encoding: .utf8) ?? "")
    }

    func testEventsReachTheOperationLogicWithTabObjects() async throws {
        let plugin = try install("events", tasks: false, browser: true, script: """
        const seen = [];
        indium.on('tabCreated', async (e) => { seen.push(e.type + ':' + e.reason + ':' + e.tab.url); });
        indium.on('download', async (e) => e.url.endsWith('.zip'));
        indium.on('toolbar', async (e) => {
          await indium.browser.setBadge(e.button, String(seen.length));
          const tabs = await indium.browser.tabs();
          const value = await tabs[0].evaluate((arg) => arg * 2, 21);
          await tabs[0].navigate('https://example.com/next');
          const opened = await indium.browser.open({ url: 'https://example.com/new', active: false });
          return { tabs: tabs.length, value, opened: opened.id, hasClose: typeof opened.close };
        });
        indium.operation.onRequest(async () => seen);
        """)
        let host = host()
        _ = host.hold(plugin) // a page is open
        var calls: [String] = []
        host.browser = { _, action, args in
            calls.append(action + (args["tab"]?.stringValue.map { "@" + $0 } ?? "") + (args["url"]?.stringValue.map { " " + $0 } ?? "")
                         + (args["text"]?.stringValue.map { "=" + $0 } ?? ""))
            switch action {
            case "tabs": return .array([.object(["id": .string("t1"), "url": .string("https://example.com/"), "active": .bool(true)])])
            case "evaluate":
                XCTAssertEqual(args["arg"]?.intValue, 21)
                XCTAssertTrue(args["body"]?.stringValue?.contains("arg * 2") == true)
                return .number(42)
            case "open": return .object(["id": .string("t2"), "url": args["url"] ?? .null, "active": .bool(false)])
            default: return .null
            }
        }
        let tab = JSHostValue.object(["id": .string("t1"), "url": .string("https://example.com/")])
        let none = await host.dispatch(plugin, "tabCreated", .object(["reason": .string("user"), "tab": tab]))
        XCTAssertNil(none)
        let zip = await host.dispatch(plugin, "download", .object(["url": .string("https://example.com/a.zip")]))
        let html = await host.dispatch(plugin, "download", .object(["url": .string("https://example.com/a.html")]))
        XCTAssertEqual(zip?.boolValue, true)
        XCTAssertEqual(html?.boolValue, false)
        let unknown = await host.dispatch(plugin, "menu", .object([:]))
        XCTAssertNil(unknown, "no handler: nothing")
        let answer = await host.dispatch(plugin, "toolbar", .object(["button": .string("grab"), "tab": tab]))
        XCTAssertEqual(answer?["tabs"]?.intValue, 1)
        XCTAssertEqual(answer?["value"]?.intValue, 42)
        XCTAssertEqual(answer?["opened"]?.stringValue, "t2")
        XCTAssertEqual(answer?["hasClose"]?.stringValue, "function")
        XCTAssertEqual(calls, ["setBadge=1", "tabs", "evaluate@t1", "navigate@t1 https://example.com/next", "open https://example.com/new"])
        // The same runtime answers the pages: the events left their mark.
        let seen = try JSONSerialization.jsonObject(with: await host.request(plugin, PluginHTTPRequest(path: "/api/seen")).body) as? [String]
        XCTAssertEqual(seen, ["tabCreated:user:https://example.com/"])
    }

    func testBrowserNeedsTheDeclaration() async throws {
        let plugin = try install("nobrowser", tasks: false, script: """
        indium.operation.onRequest(async () => {
          try { await indium.browser.tabs(); return 'allowed' } catch (e) { return e.name + ': ' + e.message }
        });
        """)
        let host = host()
        host.browser = { _, _, _ in .array([]) }
        let answer = try JSONSerialization.jsonObject(with: await host.request(plugin, PluginHTTPRequest(path: "/api/x")).body,
                                                      options: .fragmentsAllowed) as? String
        XCTAssertEqual(answer, "TypeError: this plugin did not declare a browser or a page with a url")
    }

    func testAnEventStartsTheOperationLogicAndAFailingHandlerIsLogged() async throws {
        let plugin = try install("failing", tasks: false, script: """
        indium.on('navigation', async () => { throw new Error('nope') });
        """)
        let host = host()
        _ = host.hold(plugin) // a page is open
        XCTAssertFalse(host.isRunning(plugin.id))
        let answer = await host.dispatch(plugin, "navigation", .object([:]))
        XCTAssertNil(answer)
        XCTAssertTrue(host.isRunning(plugin.id))
        XCTAssertTrue(logs.entries.contains { $0.1.contains("event navigation failed") && $0.1.contains("nope") }, "\(logs.entries)")
    }

    func testCreateCanNameARequestTheAppKept() async throws {
        let plugin = try install("refs", tasks: true, browser: true, script: """
        indium.on('download', async (e) => {
          const r = await indium.tasks.create({ files: [{ ref: e.ref, name: 'mine.zip' }] });
          try { await indium.tasks.create({ files: [{ ref: e.ref }] }); } catch (err) { return 'second: ' + err.message }
          return 'no error';
        });
        """)
        let host = host()
        var kept: [String: PluginRequestRef] = [
            "r_1": PluginRequestRef(request: TaskRequest(url: URL(string: "https://example.com/export")!,
                                                         headers: ["Cookie": "sid=1", "Referer": "https://example.com/"]), size: 99)]
        host.takeRequest = { _, ref in kept.removeValue(forKey: ref) }
        var proposed: [PluginTaskProposal] = []
        host.create = { proposal in proposed.append(proposal); return .object(["id": .string(UUID().uuidString), "managed": .bool(false)]) }
        let answer = await host.dispatch(plugin, "download", .object(["ref": .string("r_1"), "url": .string("https://example.com/export")]))
        XCTAssertEqual(answer?.stringValue, "second: request r_1 is gone (answered already) or cannot be made again")
        let file = try XCTUnwrap(proposed.first?.files.first)
        XCTAssertEqual(file.request.url.absoluteString, "https://example.com/export")
        XCTAssertEqual(file.request.headers["Cookie"], "sid=1")
        XCTAssertEqual(file.name, "mine.zip")
        XCTAssertEqual(file.size, 99)
        XCTAssertTrue(kept.isEmpty)
    }

    /// Whoever kept the request hears what became of it, once the window is through: a task, none, or an error.
    func testTheKeeperOfARequestHearsWhetherThereIsATask() async throws {
        let plugin = try install("answered", tasks: true, browser: true, script: """
        indium.on('fullscreen', async (e) => { await indium.tasks.create({ files: [{ ref: e.ref }] }); });
        """)
        let host = host()
        var heard: [Bool] = [], outcome: JSHostValue? = .object(["id": .string("1"), "managed": .bool(false)])
        host.takeRequest = { _, _ in
            var request = PluginRequestRef(request: TaskRequest(url: URL(string: "https://example.com/film.m3u8")!))
            request.answered = { heard.append($0) }
            return request
        }
        host.create = { _ in
            guard let outcome else { throw JSHostError("MessageError", "in the background") }
            return outcome
        }
        for next in [outcome, .null, nil] {
            outcome = next
            _ = await host.dispatch(plugin, "fullscreen", .object(["ref": .string("f_1")]))
        }
        XCTAssertEqual(heard, [true, false, false])
    }

    /// `{ ref }` of something only the app has (a page's media source): one task takes it, else it goes back.
    func testARefMayCarryAHandle() async throws {
        let plugin = try install("page", tasks: true, browser: true, script: """
        indium.on('mediaSource', async (e) => {
          const files = [{ ref: e.ref, name: 'x.mp4' }];
          const draft = { ok: { name: 'x', files }, cancel: { files }, folder: { files, folder: true },
            two: { files: [files[0], 'https://example.com/b'] }, both: { files: [{ ref: e.ref, url: 'https://example.com/a' }] }, other: { files, engine: 'builtin/http' } }[e.how];
          try { return await indium.tasks.create(draft) ? 'made' : 'cancelled'; } catch (error) { return error.message; }
        });
        """)
        let host = host()
        for (how, answered, released) in [("ok", "made", 0), ("cancel", "cancelled", 1), ("folder", "one file, no folder", 1),
                                          ("two", "one file, no folder", 1), ("other", "task of its own on builtin/webmse", 1), ("both", "either a ref or a url", 0)] {
            let handle = Handle()
            host.takeRequest = { _, _ in
                PluginRequestRef(request: TaskRequest(url: URL(string: "https://example.com/watch")!), name: "page.mp4",
                                 engine: EngineRef.webMSE.id, handle: handle, reissue: false)
            }
            host.create = { proposal in
                XCTAssertTrue(proposal.handle === handle, how)
                XCTAssertEqual(proposal.engine, "builtin/webmse", how)
                guard how == "ok" else { return .null }
                handle.taken = true
                return .object(["id": .string(UUID().uuidString), "managed": .bool(false)])
            }
            let answer = await host.dispatch(plugin, "mediaSource", .object(["ref": .string("m_1"), "how": .string(how)]))
            XCTAssertTrue(answer?.stringValue?.contains(answered) == true, "\(how): \(answer?.stringValue ?? "nil")")
            XCTAssertEqual(handle.released, released, how)
        }
        // An answer that is arriving: the request does without it, so other tasks may have it, too.
        for (how, given, end) in [("ok", true, "discarded"), ("two", false, "discarded"), ("other", false, "discarded"), ("cancel", true, "released")] {
            let handle = Handle()
            host.takeRequest = { _, _ in PluginRequestRef(request: TaskRequest(url: URL(string: "https://example.com/a")!), handle: handle) }
            host.create = { proposal in
                XCTAssertEqual(proposal.handle != nil, given, how)
                return how == "cancel" ? .null : .object(["id": .string(UUID().uuidString), "managed": .bool(false)])
            }
            _ = await host.dispatch(plugin, "mediaSource", .object(["ref": .string("m_1"), "how": .string(how)]))
            XCTAssertEqual([handle.released, handle.discarded], end == "released" ? [1, 0] : [0, 1], how)
        }
    }

    private final class Handle: TaskHandle {
        nonisolated let kind = TaskHandleKind.mediaSource, engine = EngineRef.webMSE
        let request = TaskRequest(url: URL(string: "https://a.test/watch")!)
        func stringify() -> String { "a page" }
        var gone: String?, taken = false, released = 0
        func release() { if !taken { released += 1 } }
        var discarded = 0
        func discard() { if !taken { discarded += 1 } }
    }

    /// `{ webview: tab }`: the app has the page, the plugin's own engine takes it.
    func testCreateMovesATabIntoATask() async throws {
        let plugin = try install("tabs", tasks: true, browser: true, script: """
        indium.on('toolbar', async (e) => {
          try { return await indium.tasks.create({ files: [{ webview: e.tab }], engine: e.engine }) ? 'made' : 'cancelled'; } catch (error) { return error.message; }
        });
        """)
        let host = host(), handle = Handle()
        var asked: [String] = [], proposed: [PluginTaskProposal] = []
        host.takeRequest = { _, ref in
            asked.append(ref)
            if ref != "tab:T-1" { throw JSHostError("MessageError", "the tab is closed") }
            return PluginRequestRef(request: TaskRequest(url: URL(string: "https://example.com/watch")!), name: "Page", engine: EngineRef.webMSE.id, handle: handle, reissue: false)
        }
        host.create = { proposed.append($0); return .null }
        func press(_ tab: String) async -> String? {
            await host.dispatch(plugin, "toolbar", .object(["button": "b", "tab": .object(["id": .string(tab)])]))?.stringValue
        }
        let first = await press("T-1"), second = await press("T-2")
        XCTAssertEqual([first, second], ["cancelled", "the tab is closed"])
        XCTAssertEqual(asked, ["tab:T-1", "tab:T-2"])
        XCTAssertTrue(proposed.first?.handle === handle)
        XCTAssertEqual(proposed.first?.files.first?.name, "Page")
        XCTAssertEqual(handle.released, 1, "the user cancelled: the page stays")
    }

    func testEventsPostedInTurnKeepTheirOrderWhileTheRuntimeStarts() async throws {
        let plugin = try install("order", tasks: false, script: """
        const seen = [];
        indium.on('n', async (e) => { seen.push(e.i) });
        indium.operation.onRequest(async () => seen);
        """)
        let host = host()
        _ = host.hold(plugin) // a page is open
        // Posted while it starts (the app's browser chains them like this), then many in a row.
        var chain: Task<Void, Never>?
        for i in 0..<20 {
            let previous = chain
            chain = Task { await previous?.value; await host.post(plugin, "n", .object(["i": .number(Double(i))])) }
        }
        await chain?.value
        var last: Task<JSHostValue?, Never>?
        for i in 20..<300 { last = await host.post(plugin, "n", .object(["i": .number(Double(i))])) }
        _ = await last?.value
        let body = await host.request(plugin, PluginHTTPRequest(path: "/api/seen")).body
        XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? [Int], Array(0..<300))
    }
}
