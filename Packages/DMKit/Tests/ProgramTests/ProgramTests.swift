import DMCore
import DMLinux
@testable import DMRuntime
import DMTestSupport
@testable import DMWasm
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

/// The same plug-in in every environment (Probe/README.md), and the same answers from each: what the interface
/// (Wasm/wit/indium.wit) promises.
@MainActor
final class ProgramTests: XCTestCase {
    override class func setUp() { Engines.chosen }

    enum Kind: String {
        /// `two`: a component with WASI 0.2 underneath, instead of 0.3. `go`: with both, written in Go.
        case script, scriptDaemon, wasm, wasmDaemon, two, twoDaemon, go, goDaemon, linux
        var isDaemon: Bool { ![.script, .wasm, .two, .go].contains(self) }
    }

    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var registry: PluginRegistry!
    private var desk: ProgramDesk!
    private var server: TestHTTPServer!
    private var engine: (any DownloadEngine)!
    private var plugin: InstalledPlugin!
    private var operations: OperationLogicHost!
    private let user = User(), logs = Lines(), jar = Jar(), media = Media()
    private var pages: [Page] = []
    static let probe = sourceFile(#filePath).deletingLastPathComponent().appendingPathComponent("Probe")

    func testAScript() async throws { try await everything(.script) }
    func testAScriptDaemon() async throws { try await everything(.scriptDaemon) }
    func testAComponent() async throws { try await everything(.wasm) }
    func testAComponentDaemon() async throws { try await everything(.wasmDaemon) }
    func testAComponentWithWASI2() async throws { try await everything(.two) }
    func testAComponentDaemonWithWASI2() async throws { try await everything(.twoDaemon) }
    func testAComponentInGo() async throws { try await everything(.go) }
    func testAComponentDaemonInGo() async throws { try await everything(.goDaemon) }
    func testALinuxDaemon() async throws { try await everything(.linux) }

    func testAScriptLeavesTheUsersFolderAlone() async throws {
        try await setUp(.script)
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("Work"), all = try XCTUnwrap(desk.folders)
        try FileManager.default.createDirectory(at: work.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: work.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: work.appendingPathComponent("sub/b.txt"))
        user.picks = { question in
            (try? all.add(work, plugin: question.prompt.plugin, task: question.task, question: question.prompt.id, writing: true)).map { .string($0.id) }
        }
        let kept = try await result("keeps")
        XCTAssertEqual(kept, try written(#"""
        {
          "folder": "InvalidModificationError", "all": "TypeError", "over": "InvalidModificationError", "nothing": "NotFoundError", "itself": "TypeError", "other": "NotFoundError", "out": "TypeError",
          "list": ["/a.txt", "/sub/b.txt"], "then": ["new", "own", false]
        }
        """#))
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: work.path).sorted(), ["a.txt", "c.txt", "sub", "sub/b.txt"])
    }

    /// Everything once more, and the same, where an environment has shorter ways to the functions with many bytes
    /// (docs/architecture-next.md, "handle"): without them all goes the way the interface says. (Linux has none.)
    func testAScriptWithoutShortcuts() async throws { try await plain(.script) }
    func testAScriptDaemonWithoutShortcuts() async throws { try await plain(.scriptDaemon) }
    func testAComponentWithoutShortcuts() async throws { try await plain(.wasm) }
    func testAComponentDaemonWithoutShortcuts() async throws { try await plain(.wasmDaemon) }
    func testAComponentWithWASI2WithoutShortcuts() async throws { try await plain(.two) }
    func testAComponentInGoWithoutShortcuts() async throws { try await plain(.go) }

    private func plain(_ kind: Kind) async throws {
        ProgramCalls.takesShortcuts = false
        defer { ProgramCalls.takesShortcuts = true }
        try await everything(kind)
    }

    /// What goes wrong in a component is the end of its task, and of nothing else.
    func testAComponentInTrouble() async throws { try await trouble(.wasm) }
    func testAComponentWithWASI2InTrouble() async throws { try await trouble(.two) }
    func testAComponentInGoInTrouble() async throws { try await trouble(.go) }

    private func trouble(_ kind: Kind) async throws {
        try await setUp(kind)
        defer { try? FileManager.default.removeItem(at: root) }
        // It dies: the task fails, and what it said last is in the log.
        let trap = try await run("trap")
        XCTAssertEqual(trap.state, .failed)
        XCTAssertTrue(trap.entries.first?.error?.contains("unreachable") == true, trap.entries.first?.error ?? "")
        XCTAssertTrue(logs.all.contains("warn: last words"), logs.all.joined(separator: "\n"))
        // It computes for ever: the others go on, and it ends when it is told to.
        let id = add("spin")
        try await wait("it computes") { self.store.liveProgress[id]?.phase == "listening" }
        let other = try await result("context")
        XCTAssertEqual(other?["word"], .string("one"))
        coordinator.pause(id)
        XCTAssertEqual(store.task(id)?.state, .paused)
        try await wait("its thread is gone", seconds: 15) { !Self.threads.contains { $0.hasPrefix("wasm.") } }
        // It has so much memory and no more.
        if kind != .go {
            let greed = try await result("greed")
            XCTAssertEqual(greed, .object(["refused": .bool(true), "had": .bool(true)]))
        }
        let link = try await result("link")
        XCTAssertEqual(link?["link"], .bool(false))
        let many = try await result("many")
        XCTAssertEqual(many, .number(3000))
        guard kind == .go else { return }
        // What Probe/go/probe/probe.go says of Go: how it waits, and how it hears of anything while it computes.
        let slept = try await result("sleep")
        XCTAssertEqual(slept, .string("slept"))
        let breath = add("breath")
        try await wait("it computes") { self.store.liveProgress[breath]?.phase == "listening" }
        coordinator.pause(breath)
        try await wait("it heard why", seconds: 3) { self.registry.storage(for: self.plugin.id).get("stopped") == "pause" }
    }

    private static let network = JSONValue.object([
        "http": .object(["status": .number(200), "body": .string("binary")]), "refused": .bool(true), "names": .array([.bool(true), .bool(false)]),
    ])

    /// What WASI itself has for the network: HTTP goes the app's way, and the app does the TLS, too.
    func testAComponentHasWASIsNetwork() async throws {
        try await setUp(.wasm)
        defer { try? FileManager.default.removeItem(at: root) }
        let http = try await result("wasi")
        XCTAssertEqual(http, Self.network)
        let (port, tls) = try SocketTests.untrusted(in: root)
        defer { tls.terminate() }
        var answer: JSONValue?
        for _ in 0..<50 {
            answer = try await result("tls", options: ["host": .string("127.0.0.1"), "port": .number(Double(port))])
            if answer?["error"]?.stringValue?.contains("Refused") != true { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(answer?["error"]?.stringValue?.lowercased().contains("certificate"), true, "\(String(describing: answer))")
        if Self.isOnline {
            answer = try await result("tls", options: ["host": .string("example.com")])
            XCTAssertEqual(answer, .object(["open": .string("Some('H')")]))
        }
    }

    private static let isOnline = ProcessInfo.processInfo.environment["INDIUM_ONLINE"] != nil

    /// WASI 0.2 goes the same way.
    func testAComponentHasTheHTTPOfWASI2() async throws {
        try await setUp(.two)
        defer { try? FileManager.default.removeItem(at: root) }
        let http = try await result("wasi")
        XCTAssertEqual(http, Self.network)
    }

    func testWhatIsNoComponentIsToldApart() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wasm")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]).write(to: file)
        XCTAssertThrowsError(try WasmModule(file, cache: nil)) { XCTAssertTrue($0.localizedDescription.contains("wasm32-wasip3"), $0.localizedDescription) }
        try Data("hello".utf8).write(to: file)
        XCTAssertThrowsError(try WasmModule(file, cache: nil))
    }

    /// What was compiled is kept, and used the next time.
    func testACompiledComponentIsKept() throws {
        let file = Self.probe.appendingPathComponent("wasm/probe-task.wasm"), kept = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).cwasm")
        defer { try? FileManager.default.removeItem(at: kept) }
        // (Windows lets nobody write to a file whose code is in use.)
        do {
            let first = try WasmModule(file, cache: kept)
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
            // (Read from there: the component itself is not looked at.)
            let second = try WasmModule(file.deletingLastPathComponent().appendingPathComponent("not there"), cache: kept)
            XCTAssertEqual(first.functions, second.functions)
        }
        try Data("damaged".utf8).write(to: kept)
        XCTAssertTrue(try WasmModule(file, cache: kept).has("engine.start"))
    }

    func testWhatWasCompiledGoesWithItsPlugin() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for id in ["local/one", "local/two"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(CompiledPrograms.name(id)), withIntermediateDirectories: true)
        }
        CompiledPrograms.keep(only: ["local/two", "local/three"], in: folder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["local_two"])
    }

    #if canImport(Darwin)
    private static var threads: [String] {
        var list: thread_act_array_t?, count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return [] }
        return (0..<Int(count)).compactMap { i in
            var name = [CChar](repeating: 0, count: 64)
            guard let thread = pthread_from_mach_thread_np(list[i]), pthread_getname_np(thread, &name, 64) == 0 else { return nil }
            return String(cString: name)
        }
    }
    #else
    // Nobody tells their names there.
    private static let threads: [String] = []
    #endif

    // MARK: What is wanted

    private func everything(_ kind: Kind) async throws {
        try await setUp(kind)
        defer {
            (engine as? PluginDaemonEngine)?.shutDown()
            try? FileManager.default.removeItem(at: root)
        }
        try await offers()
        try await tasks(kind)
        try await events()
        if kind == .linux { try await settingFiles() }
        if kind.isDaemon {
            try await daemon()
            try await label(kind)
        }
    }

    /// While it runs it is known whose threads its are, and not a moment longer.
    private func label(_ kind: Kind) async throws {
        let engine = try XCTUnwrap(engine as? PluginDaemonEngine), id = engine.ref.id
        #if !os(Windows)
        // (Nothing is recorded there yet: CCrash.)
        // (Nor of the test before, whose program may take a moment to end.)
        let own = kind == .linux ? "linux" : kind == .scriptDaemon ? "js" : "wasm"
        try await wait("only \(own)") { Set(CrashRecorder.running.filter { $0.plugin == id }.map(\.engine)) == [own] }
        #endif
        engine.shutDown()
        try await wait("no longer") { !CrashRecorder.running.contains { $0.plugin == id } }
    }

    private func offers() async throws {
        func ask(_ url: String) async throws -> EngineAnswer? { try await engine.add(EngineOffer(TaskRequest(url: URL(string: url)!))) }
        func refusal(_ url: String) async -> Error? { do { _ = try await ask(url); return nil } catch { return error } }
        let no = try await ask("probe://no/x")
        XCTAssertNil(no)
        let asIs = try await ask("probe://begin/x")
        XCTAssertNotNil(asIs)
        XCTAssertNil(asIs?.files)
        let list = try await ask("probe://list/x")
        XCTAssertEqual(list?.name, "Album")
        XCTAssertEqual(list?.files?.map(\.name), ["a.bin", "b.bin"])
        XCTAssertEqual(list?.files?.map(\.path), ["", "sub"])
        XCTAssertEqual(list?.files?.first?.size, 5)
        XCTAssertEqual(list?.files?.first?.request.url.absoluteString, "https://a.test/a.bin")
        XCTAssertEqual(list?.files?.first?.request.headers["X-Probe"], "1")
        XCTAssertEqual(list?.files?.last?.request.url.absoluteString, "probe://list/x")
        XCTAssertEqual(list?.files?.last?.request.labels["n"], "1")
        let login = await refusal("probe://login/x") as? PluginNeedsUser, settings = await refusal("probe://settings/x") as? PluginNeedsUser
        XCTAssertEqual(login?.kind, .login("site"))
        XCTAssertEqual(login?.message, "sign in")
        XCTAssertEqual(settings?.kind, .settings)
        let message = await refusal("probe://message/x")
        XCTAssertEqual(message?.localizedDescription, "told you")
        // A file the user picked, by its code.
        let picked = root.appendingPathComponent("my.list")
        try Data("abcdefg".utf8).write(to: picked)
        let file = try await engine.add(EngineOffer(try PickedFile(picked, engine: engine.ref)))
        // (Mounted, too: all of it, which nobody can change.)
        XCTAssertEqual(file?.files?.map(\.name), ["my.list", "cde", "abcdefg true"])
        XCTAssertEqual(try String(contentsOf: picked, encoding: .utf8), "abcdefg")
    }

    private func written(_ json: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)) }

    /// Folders the user picked: the functions of a handle and what the environment makes of it do the same.
    private func folders(_ kind: Kind) async throws {
        let fm = FileManager.default, work = root.appendingPathComponent("User/Work"), look = root.appendingPathComponent("User/Look")
        try fm.createDirectory(at: work.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: look, withIntermediateDirectories: true)
        for (file, text) in [("Work/a.txt", "hello"), ("Work/sub/b.txt", "deep"), ("Look/r.txt", "look"), ("secret.txt", "secret")] {
            try Data(text.utf8).write(to: root.appendingPathComponent("User/" + file))
        }
        // The user's own link: it leads nobody out, and stays.
        try fm.createSymbolicLink(at: work.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("User/secret.txt"))
        let all = try XCTUnwrap(desk.folders)
        var asked: [String] = []
        user.picks = { question in
            asked.append("\(question.prompt.title) \(question.prompt.writes == true)")
            let url = question.prompt.id == "work" ? work : look
            return (try? all.add(url, plugin: question.prompt.plugin, task: question.task, question: question.prompt.id, writing: question.prompt.writes == true)).map { .string($0.id) }
        }
        defer { user.picks = nil }
        let done = try await result("handles")
        // "Work", with its disk's name before it where the temporary folder is not on the system's own.
        let one = PickedFolders(in: nil), shown = one.name(try one.add(work, plugin: "", task: nil, question: "", writing: false))
        XCTAssertEqual(done, try written(#"""
        {
          "about": ["folder", "\#(shown)", true, false], "same": true, "mode": "direct",
          "list": [["a.txt", false, 5], ["sub", true, null]], "part": "ee", "written": "onetwo",
          "errors": ["NotFoundError", "TypeError", "TypeError", "InvalidModificationError", null, "NotAllowedError", "NotAllowedError"],
          "mounted": { "read": "onetwo", "moved": true, "back": "from inside", "missing": true, "look": "look", "write": true, "remove": true },
          "leaks": false, "gone": true, "still": "from inside"
        }
        """#))
        XCTAssertEqual(asked, ["Work true", "Look false"], "the same question is asked once")
        XCTAssertEqual(try fm.subpathsOfDirectory(atPath: work.path).sorted(), ["link", "native.txt", "new", "new/c.txt", "sub", "sub/a.txt", "sub/b.txt"])
        XCTAssertEqual(try fm.subpathsOfDirectory(atPath: look.path), ["r.txt"])
        if kind == .linux {
            let mounts = try await result("mounts")
            XCTAssertEqual(mounts, try written(#"""
            {
              "locked": "read-only file system", "unknown": "no such file or directory", "path": "no such file or directory", "real": "operation not permitted", "proc": "operation not permitted",
              "nowhere": "no such file or directory", "first": null, "same": "device or resource busy", "second": null, "function": "NotSupportedError",
              "listed": ["<id> /srv/b indium ro,direct 0 0", "<id> /mnt/a\\040b indium rw,direct 0 0"], "narrower": true, "busy": "device or resource busy", "free": null,
              "app": "operation not permitted", "data": "operation not permitted", "empty": true, "left": "remove /srv/b/fresh: read-only file system"
            }
            """#))
        }

        // The user takes it back while the program has it.
        let id = add("lost")
        try await wait("it reads there") { self.store.liveProgress[id]?.phase == "from inside" }
        let given = try XCTUnwrap(all.all(of: plugin.id).first { $0.task == id })
        all.takeBack(given.id)
        try await Task.sleep(nanoseconds: 100_000_000)
        engine.priority(id, [WantedFile(entry: UUID(), path: "x", rank: 1, ranges: [])])
        let lost = try await ending(id)
        XCTAssertEqual(lost.engineState, try written(#"{ "functions": "InvalidStateError", "native": true }"#))
        XCTAssertTrue(fm.fileExists(atPath: work.appendingPathComponent("native.txt").path))
    }

    /// The tasks that need nobody but the program.
    private func tasks(_ kind: Kind) async throws {
        let bare: JSONValue = .array([])
        let begun = try await result("begin", headers: ["X-Probe": "1"], options: ["depth": .number(2)])
        XCTAssertEqual(begun, .object([
            "files": .array([.object(["name": .string("x"), "path": .string(""), "size": .null])]), "kind": .string("unknown"), "name": .null, "saved": .null,
            "children": bare, "pages": bare, "choose": .bool(false), "file": .null, "url": .string("probe://begin/x"),
            "headers": .object(["X-Probe": .string("1")]), "options": .object(["depth": .number(2)]),
        ]))
        let context = try await result("context")
        XCTAssertEqual(context, .object(["api": .string(PluginAPI.version.description), "word": .string("one"), "languages": .array([.string("fr"), .string("en")]), "language": .string("en"),
                                         "texts": .object(["Hi": .string("Hello")])]))
        let folder = try await result("folder")
        XCTAssertEqual(folder, .object(["text": .string("hello there"), "size": .number(11), "old": .bool(false), "outside": .bool(true)]))
        // The folder is seen as it is from both sides: a name the disk would change is refused, and what is reported is there.
        let names = try await run("names")
        #if os(Windows)
        let forbidden = "\"*:<>?\\|", reserved = true
        #elseif canImport(Darwin)
        let forbidden = ":", reserved = false
        #else
        let forbidden = "", reserved = false
        #endif
        XCTAssertEqual(names.engineState, .object(["colon": .bool(forbidden.contains(":")), "own": .string("direct"), "mode": .string("direct"), "names": .string("utf8"),
                                             "forbidden": .string(forbidden), "reserved": .bool(reserved), "maxName": .number(255)]), names.entries.first?.error ?? "")
        XCTAssertEqual(names.entries.map { [$0.path, $0.name] }, [[".config", "a.txt"], ["", "b.txt"]])
        for (entry, text) in zip(names.entries, ["dot", "one"]) {
            let place = layout.destination(for: entry, in: names, fallbackName: "?")
            XCTAssertEqual(try? String(contentsOf: place, encoding: .utf8), text, place.path)
        }
        let storage = try await result("storage")
        XCTAssertEqual(storage, .object(["before": .null, "now": .string("v"), "keys": .array([.string("k")]), "after": .null, "full": .string("QuotaExceededError")]))
        // As Node.js computes it.
        let crypto = try await result("crypto")
        XCTAssertEqual(crypto, .object([
            "digest": .string("bce0aff19cf5aa6a7469a30d61d04e4376e4bbf6381052ee9e7f33925c954d52"), "empty": .string("da39a3ee5e6b4b0d3255bfef95601890afd80709"),
            "hmac": .string("baf68b70c286276f6ec1b464561e35724e4aa0736e3d129032d307708f3dc7f8040ed8b77baeccb2a0ca351496b8d6a2a70d05ff1cb3ffa60097bd86d213dc67"),
            "cbc": .array([.string("b267880b277404060df3439246e5675a57f070e7"), .bool(true)]), "ctr": .array([.string("36f385570ebf05ba25cf6e5699dbd38b3b48cc17"), .bool(true)]),
            "gcm": .array([.string("b0a3445fb5bcbe796d07875065b1ac5fdfa7098b"), .bool(true)]), "altered": .string("OperationError"), "unknown": .string("NotSupportedError"),
        ]))
        try await folders(kind)
        let subtask = try await result("subtask")
        XCTAssertEqual(subtask, .object(["engine": .string("builtin/http"), "first": .string("queued"), "same": .bool(true), "state": .string("completed"),
                                         "files": .array([.object(["path": .string("data.bin"), "size": .number(6), "received": .number(6)])])]))
        let refused = try await result("refused")
        XCTAssertEqual(refused, .object(["scheme": .string("TypeError"), "page": .string("NotAllowedError"), "host": .string("TypeError")]))
        let fetched = try await result("fetch")
        XCTAssertEqual(fetched, .object(["status": .number(202), "type": .string("text/plain"), "body": .string("POST /echo?q=1 yes body")]))
        let jar = try await result("jar")
        XCTAssertEqual(jar, .object(["before": .bool(true), "cleared": .bool(false), "loaded": .bool(true), "list": .array([.string("mine")]),
                                     "cookies": .array([.array([.string("sid"), .string("1")])]), "other": .string("NotAllowedError"), "left": bare]))
        let media = try await result("media")
        XCTAssertEqual(media, .object(["probed": .object(["format": .object(["duration": .string("1.5")])]), "last": .number(1.5), "failed": .string("Error")]))
        let socket = try await result("socket")
        XCTAssertEqual(socket, .object(["answer": .string("200"), "body": .string("binary"), "refused": .bool(true)]))
        let failed = try await run("fail")
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.entries.first?.error, "told you")
        let login = try await run("login")
        XCTAssertEqual(login.state, .needsUser)
        XCTAssertEqual(login.needsLogin, "site")
        XCTAssertEqual(login.entries.first?.error, "again")
    }

    /// The tasks that hear something meanwhile.
    private func events() async throws {
        // What somebody plays, and what is told of the task.
        var id = add("play")
        try await wait("progress") { self.store.liveProgress[id]?.phase == "half" }
        let progress = try XCTUnwrap(store.liveProgress[id])
        XCTAssertEqual([progress.receivedBytes, progress.expectedBytes, progress.downloadRate], [40, 100, 7])
        XCTAssertEqual(progress.info, ["peers": .string("3")])
        XCTAssertEqual(store.task(id)?.title, "film.mkv")
        engine.priority(id, [WantedFile(entry: UUID(), path: "film.mkv", rank: 1, ranges: [0..<9])])
        var value = try await ending(id)
        XCTAssertEqual(value.engineState, .array([.object(["path": .string("film.mkv"), "rank": .number(1), "ranges": .array([.array([.number(0), .number(9)])]), "times": .array([])])]))

        // A page, and what it says.
        id = add("page")
        try await wait("the page is open") { self.pages.last?.asked == "return arg.x" }
        pages.last?.onEvent?(.message(["deep": [1, 2]], url: URL(string: "https://a.test/frame"), mainFrame: false))
        value = try await ending(id)
        XCTAssertEqual(value.engineState, .object(["url": .string("https://a.test/page"), "title": .string("A page"), "value": .array([.number(1), .string("two")]),
                                                   "data": .object(["deep": .array([.number(1), .number(2)])]), "from": .string("https://a.test/frame"),
                                                   "mainFrame": .bool(false), "pages": .number(1), "left": .number(0)]))
        XCTAssertEqual(pages.last?.isEnded, true)

        // Questions.
        id = add("ask")
        for answer in [JSONValue.object(["word": .string("secret")]), .array([.number(0), .number(2)]), nil] {
            try await wait("asked") { self.user.questions.count > 0 }
            XCTAssertEqual(store.task(id)?.state, .needsUser)
            user.answer(answer)
        }
        value = try await ending(id)
        XCTAssertEqual(value.engineState, .object(["form": .object(["word": .string("secret")]), "files": .array([.string("a"), .string("c")]), "closed": .null]))

        // Settings, and what the user changes of the task.
        id = add("settings")
        try await wait("listening") { self.store.liveProgress[id]?.phase == "listening" }
        engine.settingsChanged(SettingsChange(settings: ["word": .string("two"), "server": .string(server.baseURL)], changed: ["word"]))
        value = try await ending(id)
        XCTAssertEqual(value.engineState, .object(["word": .string("two"), "changed": .array([.string("word")]), "now": .string("two")]))
        id = add("update")
        try await wait("listening") { self.store.liveProgress[id]?.phase == "listening" }
        engine.update(id, .options(["depth": .number(3)]))
        value = try await ending(id)
        XCTAssertEqual(value.engineState, .object(["options": .object(["depth": .number(3)])]))

        // The parts of the work, what its fields are like, and what the user does.
        id = add("work")
        for (i, change) in [EngineUpdate.action("save"), .leftOut(["a.txt"]), .renamed(from: "a", to: "b"), .again(["a.txt"])].enumerated() {
            try await wait("it heard \(i)") { self.store.liveProgress[id]?.phase == "heard \(i)" }
            if i == 0 {
                let task = try XCTUnwrap(store.task(id)), fields = task.usable(plugin.manifest.fields(.taskOptions))
                XCTAssertEqual(task.stages, [TaskStage(id: "get", title: "Getting", weight: 80), TaskStage(id: "make", title: "Making", weight: 20)])
                XCTAssertEqual(task.stage?.title, "Making")
                XCTAssertEqual(task.fractionCompleted, 0.5)
                XCTAssertEqual(task.overallFraction, 0.9)
                XCTAssertEqual(store.liveProgress[id]?.uploadRate, 5)
                XCTAssertEqual(task.goesOnElsewhere, true)
                XCTAssertEqual(task.descriptor?.options["depth"], .number(4))
                XCTAssertEqual(fields.map(\.field.title), ["Deep", "Save"])
                XCTAssertEqual(fields.map(\.isEnabled), [false, true])
                guard case .from(let origin) = coordinator.bytes(of: task.entries[0].id, in: id, at: 50) else { return XCTFail("nobody says where the rest is") }
                XCTAssertEqual(origin.request.url.path, "/film.mkv")
                XCTAssertEqual(origin.request.headers.map(\.name), ["X-Probe"])
            }
            coordinator.update(id, change)
        }
        value = try await ending(id)
        XCTAssertEqual(value.engineState, .object(["heard": .array(["action save", "leftOut a.txt", "renamed a b", "again a.txt"].map { .string($0) }),
                                                   "done": .bool(false), "again": .array([])]))
        XCTAssertNil(value.stageProgress)
        XCTAssertNil(value.goesOnElsewhere)

        // A button of a task that is done: a program is started to hear it, and the task stays what it is.
        let storage = registry.storage(for: plugin.id)
        XCTAssertEqual(storage.get("action"), "save")
        try storage.set("action", "")
        XCTAssertEqual(value.usable(plugin.manifest.fields(.taskOptions)).map(\.field.name), ["save"])
        coordinator.update(id, .action("save"))
        try await wait("it was started for the button") { storage.get("action") == "save" }
        XCTAssertEqual(store.task(id)?.state, .completed)
        // It goes, and nothing of it runs: the program hears that, too.
        coordinator.delete(id, deleteFiles: true)
        XCTAssertNil(store.task(id))
        try await wait("it heard that the task is gone") { storage.get("stopped")?.hasPrefix("cancel true probe://work/x {") == true }

        // Told to stop.
        id = add("stop")
        try await wait("listening") { self.store.liveProgress[id]?.phase == "listening" }
        coordinator.pause(id)
        try await wait("it heard why") { self.registry.storage(for: self.plugin.id).get("stopped") == "pause" }
        XCTAssertEqual(store.task(id)?.state, .paused)
    }

    private func daemon() async throws {
        let engine = try XCTUnwrap(engine as? PluginDaemonEngine)
        func ask(_ path: String, body: Data? = nil, query: String? = nil) async -> PluginHTTPResponse {
            await engine.request(PluginHTTPRequest(method: body == nil ? "GET" : "POST", path: path, query: query, headers: ["X-Probe": "yes"], body: body))
        }
        func json(_ response: PluginHTTPResponse) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: response.body) }
        let echo = await ask("/api/echo", body: Data("hi".utf8), query: "a=1&b=2")
        XCTAssertEqual(echo.status, 201)
        XCTAssertEqual(echo.headers["x-probe"], "yes")
        XCTAssertEqual(try json(echo), .object(["method": .string("POST"), "query": .string("a=1&b=2"), "body": .string("hi")]))
        let bytes = await ask("/api/bytes")
        XCTAssertEqual(bytes.body, Data([0, 255, 16]))
        let wrong = await ask("/api/nowhere")
        XCTAssertEqual(wrong.status, 500)
        XCTAssertEqual(try json(wrong), .object(["error": .string("told you")]))

        // New tasks: the user agrees, and the program goes on adding to it; the next time they do not.
        var asked: [PluginTaskProposal] = []
        operations.create = { proposal in
            asked.append(proposal)
            guard asked.count == 1 else { return .null }
            var task = DownloadTask.made(of: proposal.files, named: proposal.name, engine: .http, source: TaskSource(pluginID: self.plugin.id))
            task.managedBy = self.plugin.id
            task.entries = task.entries.map { var entry = $0; entry.state = .paused; return entry }
            self.store.add(task)
            return ["id": .string(task.id.uuidString), "managed": true]
        }
        operations.mine = { _ in [PluginTaskSummary(id: "1", title: "Mine", state: "paused", received: 0, expected: nil, engine: "e")] }
        let handles = PluginTaskHandles(coordinator: coordinator, isActive: { _ in true })
        operations.handle = { try handles.call($0, action: $1, id: $2, args: $3) }
        let made = await ask("/api/create")
        XCTAssertEqual(try json(made), .object(["managed": .bool(true), "added": .number(1), "files": .array(["a.bin", "b.bin", "c.bin"].map { .string($0) }),
                                                "mine": .array([.string("Mine")])]), String(decoding: made.body, as: UTF8.self))
        XCTAssertEqual(asked.first?.name, "Made")
        XCTAssertEqual(asked.first?.options, ["depth": .number(2)])
        XCTAssertEqual(asked.first?.files.map(\.request.url.absoluteString), ["https://a.test/a.bin", "https://a.test/b.bin"])
        let not = await ask("/api/create")
        XCTAssertEqual(try json(not), .object(["made": .null]))

        // Its browser: what happens there, and what it does with it.
        let tab: JSHostValue = ["id": "t1", "url": "https://a.test/", "title": "A tab", "loading": false, "active": true, "progress": 1, "discarded": false, "task": false]
        let able: JSHostValue = ["reissue": true, "resume": false, "background": false]
        var calls: [String] = []
        operations.browser = { _, method, params in
            calls.append(method)
            switch method {
            case "tabs": return [tab]
            case "evaluate": return params["arg"] ?? .null
            case "open": return .object(tab.objectValue!.merging(["url": params["url"] ?? .null, "active": params["active"] ?? .null]) { $1 })
            case "requests":
                return [["ref": "s_1", "media": "hls", "url": "https://a.test/m", "method": "GET", "headers": ["Referer": "https://a.test/"], "response": ["size": 7], "can": able, "playing": true]]
            case "present": throw JSHostError("MessageError", "the plugin's screen is not open")
            default: return .null
            }
        }
        let download: JSHostValue = ["ref": "r_1", "asked": true, "by": "user", "content": "http", "url": "https://a.test/f", "method": "GET", "headers": [:],
                                     "response": ["type": "text/plain"], "can": able, "tab": tab]
        var isHeard = await operations.heard(plugin, "download", download)
        XCTAssertTrue(isHeard)
        await operations.dispatch(plugin, "message", ["data": ["n": 1], "url": "https://a.test/frame", "mainFrame": false, "tab": tab])
        isHeard = await operations.heard(plugin, "tabActivated", ["tab": tab])
        XCTAssertFalse(isHeard, "nobody listens")
        for (url, wanted) in [("mailto:x", true), ("tel:1", false)] {
            let may = await operations.dispatch(plugin, "openApp", ["url": .string(url), "tab": tab])
            XCTAssertEqual(may?.boolValue, wanted)
        }
        let browsed = await ask("/api/browser")
        XCTAssertEqual(try json(browsed), .object([
            "heard": .array([.array([.string("download"), .string("r_1"), .string("text/plain"), .bool(true), .string("t1")]),
                             .array([.string("message"), .object(["n": .number(1)]), .string("https://a.test/frame"), .bool(false), .string("A tab")])]),
            "title": .string("A tab"), "value": .object(["a": .array([.number(1)])]), "opened": .string("https://a.test/new"),
            "found": .array([.string("s_1"), .number(7), .string("https://a.test/")]), "wrong": .string("MessageError"), "records": .null,
        ]), String(decoding: browsed.body, as: UTF8.self))
        XCTAssertEqual(calls, ["tabs", "evaluate", "setBadge", "requests", "open", "present", "record"])
        // An open tab keeps it.
        let hold = operations.hold(plugin)
        engine.idleTimeout = 0
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(engine.isRunning)
        engine.idleTimeout = 30
        hold?.end()

        // One of its tasks has another state.
        engine.taskChanged(["id": "1", "title": "Mine", "state": "completed", "received": 1, "expected": .null, "engine": "e"])
        let states = await ask("/api/states")
        XCTAssertEqual(try json(states), .object(["states": .array([.string("completed")])]))

        // Started again, it hears of its tasks first.
        engine.shutDown()
        let known = await ask("/api/known")
        let titles = try json(known)["known"]?.arrayValue ?? []
        XCTAssertEqual(titles.count, store.tasks.filter { $0.engine.id == engine.ref.id }.count)
        XCTAssertTrue(titles.contains(.object(["title": .string("stop"), "state": .string("paused")])), "\(titles)")
    }

    // MARK: Helpers

    private func add(_ scenario: String, headers: [String: String] = [:], options: [String: JSONValue] = [:]) -> UUID {
        let request = TaskRequest(url: URL(string: "probe://\(scenario)/x")!, headers: headers)
        let task = DownloadTask(title: scenario, kind: .unknown, engine: engine.ref, entries: [TaskEntry(name: "x", request: request)],
                                descriptor: TaskDescriptor(engine: engine.ref.id, requests: [.request(request)], options: options))
        coordinator.add(task)
        return task.id
    }

    private func ending(_ id: UUID) async throws -> DownloadTask {
        try await wait("\(store.task(id)?.title ?? "") ends") { self.store.task(id).map { [.completed, .failed].contains($0.state) || $0.needsLogin != nil } ?? true }
        return try XCTUnwrap(store.task(id))
    }

    private func run(_ scenario: String, headers: [String: String] = [:], options: [String: JSONValue] = [:]) async throws -> DownloadTask {
        try await ending(add(scenario, headers: headers, options: options))
    }

    /// What it kept.
    private func result(_ scenario: String, headers: [String: String] = [:], options: [String: JSONValue] = [:]) async throws -> JSONValue? {
        let task = try await run(scenario, headers: headers, options: options)
        XCTAssertEqual(task.state, .completed, "\(scenario): \(task.entries.first?.error ?? "")\n" + logs.all.suffix(8).joined(separator: "\n"))
        return task.engineState
    }

    private func wait(_ what: String, seconds: Double = 60, file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else {
                XCTFail("\(what)\n" + logs.all.suffix(12).joined(separator: "\n"), file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// `/indium/settings`: what programs find that know nothing of Indium.
    private func settingFiles() async throws {
        // As the interface has them, but not what is secret.
        var all: [String: JSONValue] = ["server": .string(server.baseURL), "word": .string("two"), "key": .string("secret"), "a/b": .string("no file's name"),
                                        "depth": .number(3), "ratio": .number(1.5), "on": .bool(true), "none": .null, "text": .string("two lines\n of it\n"), "list": .array([.number(1), .string("x")])]
        engine.settingsChanged(SettingsChange(settings: all, changed: []))
        let id = add("setting-files")
        try await wait("listening") { self.store.liveProgress[id]?.phase == "listening" }
        all["word"] = .string("three")
        all["text"] = nil
        all["new"] = .string("")
        engine.settingsChanged(SettingsChange(settings: all, changed: ["word", "text", "new"]))
        let value = try await ending(id)
        var files: [String: JSONValue] = ["server": .string(server.baseURL), "word": .string("two"), "depth": .string("3"), "ratio": .string("1.5"), "on": .string("true"),
                                          "text": .string("two lines\n of it\n"), "list": .string(#"[1,"x"]"#)]
        XCTAssertEqual(value.engineState?["before"], .object(files))
        files["word"] = .string("three")
        files["text"] = nil
        files["new"] = .string("")
        XCTAssertEqual(value.engineState?["after"], .object(files))
        XCTAssertEqual(value.engineState?["refused"], .array([.bool(true), .bool(true), .bool(true)]))
        XCTAssertEqual(value.engineState?["open"], .string("two"), "who has it open reads the old one")
        XCTAssertEqual(value.engineState?["key"], .string("secret"), "the interface has all of them")
    }

    private func setUp(_ kind: Kind) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("program-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport.shared))
        coordinator.originTransport = URLSessionTransport.shared
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        desk = ProgramDesk(coordinator: coordinator)
        desk.prompter = user
        desk.folders = PickedFolders(in: nil)
        desk.openPage = { [unowned self] _ in
            pages.append(Page())
            return pages.last!
        }
        coordinator.onTaskChange = { [desk] in desk?.taskChanged($0) }
        server = try TestHTTPServer { request in
            if request.path == "/data.bin" { return .init(body: Data("binary".utf8)) }
            guard request.path.hasPrefix("/echo") else { return .init(status: 404) }
            let text = "\(request.method) \(request.path) \(request.headers["x-probe"] ?? "") \(String(decoding: request.body, as: UTF8.self))"
            return .init(status: 202, headers: [("Content-Type", "text/plain")], body: Data(text.utf8))
        }
        let folder = root.appendingPathComponent("src/probe")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let environment = try place(kind, in: folder)
        let area = """
        "accepts": { "schemes": ["probe"] }, "parameters": ["url", "firewall", "headers", { "file": ["list"] }], "handles": ["remove", "leaveOut", "rename", "again"],
        "permissions": { "network": ["127.0.0.1", "localhost", "a.test"\(Self.isOnline ? #", "example.com""# : "")], "cookies": "managed", "sockets": ["tcp"], "storage": true, "tasks": true, "web": { "navigate": ["a.test"] } }
        """
        try Data("""
        { "id": "probe", "name": "Probe", "version": "1", "type": "\(kind.isDaemon ? "daemon" : "task")", "language": "zh-Hant",
          "settings": [{ "name": "server", "title": "Server", "type": "string" }, { "name": "word", "title": "Word", "type": "string", "value": "one" }, { "name": "key", "title": "Key", "type": "secret" }],
          "taskOptions": [{ "name": "depth", "title": "Depth", "type": "number", "step": 1 }, { "name": "save", "title": "Save", "type": "action", "whenDone": true }],
          "\(kind.isDaemon ? "runtime" : "engine")": { \(environment.fields), \(area)\(kind.isDaemon ? #", "browser": { "toolbar": [{ "id": "go" }] }"# : "") } }
        """.utf8).write(to: folder.appendingPathComponent("plugin.json"))
        plugin = try registry.install(from: folder, namespace: "local")
        try registry.saveSettings(["server": .string(server.baseURL)], for: plugin.id)
        plugin.languages = ["fr", "en"]
        var texts = PluginTexts(name: "Probe")
        texts.texts = ["Hi": "Hello"]
        plugin.manifest.locales = ["en": texts]
        plugin.manifest = plugin.manifest.localized(for: plugin.languages)
        let context: @MainActor () -> PluginScriptContext = { [unowned self] in
            PluginScriptContext(plugin: plugin, settings: registry.settingValues(for: plugin.id), storage: AlmostFull(registry.storage(for: plugin.id)), logger: logs.logger,
                                cookieJar: jar, cookieSnapshots: CookieSnapshots(directory: registry.stateFile("jar", for: plugin.id)), media: media, sockets: HostSockets())
        }
        operations = OperationLogicHost(context: { _ in context() })
        if kind.isDaemon {
            let daemon = PluginDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, dataFolder: registry.stateFile("data", for: plugin.id),
                                            environment: environment.program, context: context)
            daemon.coordinator = coordinator
            daemon.desk = desk
            daemon.operations = operations
            operations.daemon = { [weak daemon] _ in daemon }
            engine = daemon
        } else {
            let own = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store, environment: environment.program, context: context)
            own.coordinator = coordinator
            own.desk = desk
            engine = own
        }
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
    }

    /// Puts the program there; what the manifest says of it.
    private func place(_ kind: Kind, in folder: URL) throws -> (fields: String, program: ProgramEnvironment) {
        switch kind {
        case .script, .scriptDaemon:
            let script = try String(contentsOf: Self.probe.appendingPathComponent("js/probe.js"), encoding: .utf8)
            try ((kind.isDaemon ? "const DAEMON = true;\n" : "") + script).write(to: folder.appendingPathComponent("probe.js"), atomically: true, encoding: .utf8)
            return (#""env": "js", "entry": "probe.js""#, .script)
        case .wasm, .wasmDaemon:
            let name = kind.isDaemon ? "probe-daemon.wasm" : "probe-task.wasm"
            try FileManager.default.copyItem(at: Self.probe.appendingPathComponent("wasm/\(name)"), to: folder.appendingPathComponent(name))
            return (#""env": "wasm", "entry": "\#(name)""#, .wasm)
        case .two, .twoDaemon, .go, .goDaemon:
            let program = [.two, .twoDaemon].contains(kind) ? "wasm/probe-two.wasm" : "go/probe.wasm"
            try FileManager.default.copyItem(at: Self.probe.appendingPathComponent(program), to: folder.appendingPathComponent("probe.wasm"))
            return (#""env": "wasm", "entry": "probe.wasm""#, .wasm)
        case .linux:
            guard LinuxBackend.isAvailable else { throw XCTSkip("no Linux backend on this platform") }
            return (#""env": "linux", "image": "alpine:3.22.8", "overlay": "overlay.zip", "init": "/opt/probe", "port": 7317"#, .linux(try LinuxProbe.environment(root, overlay: folder.appendingPathComponent("overlay.zip"))))
        }
    }

    // MARK: Stand-ins

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        var all: [String] { lock.withLock { lines } }
        var logger: PluginLogger { PluginLogger { [self] line in lock.withLock { lines.append("\(line.level.rawValue): \(line.text)") } } }
    }

    @MainActor private final class User: ProgramPrompter {
        var questions: [ProgramQuestion] = []
        nonisolated init() {}
        /// Answers a question about a folder.
        var picks: ((ProgramQuestion) -> JSONValue?)?
        func show(_ question: ProgramQuestion) {
            if question.prompt.kind == .folder { question.answer(picks?(question)) } else { questions.append(question) }
        }
        func hide(_ question: ProgramQuestion) { questions.removeAll { $0 === question } }
        func remind(_ question: ProgramQuestion) {}
        func answer(_ value: JSONValue?) { questions.removeFirst().answer(value) }
    }

    @MainActor private final class Page: ProgramPage {
        let id = UUID().uuidString, title = "A page", isLoading = false, isGiven = false, isMoved = false
        var url: URL?, isEnded = false, asked = ""
        var onEvent: ((ProgramPageEvent) -> Void)?
        nonisolated init() {}
        func navigate(_ url: URL, timeout: TimeInterval, until: PluginWebPageWaitUntil) async throws {
            guard url.host == "a.test" else { throw JSHostError("NotAllowedError", "not declared") }
            self.url = url
        }
        func perform(_ action: ProgramPageAction) {}
        func evaluate(_ body: String, arg: JSHostValue) async throws -> JSHostValue {
            asked = body
            return arg["x"] ?? .null
        }
        func addScript(_ source: String, atEnd: Bool) throws {}
        func record(_ on: Bool) throws {}
        func end() {
            isEnded = true
            onEvent?(.closed(by: "program"))
        }
    }

    private final class Jar: CookieJar, @unchecked Sendable {
        private let lock = NSLock()
        private var cookies: [HTTPCookie] = [HTTPCookie(properties: [.name: "sid", .value: "1", .domain: "a.test", .path: "/"])!]
        func allCookies() async -> [HTTPCookie] { lock.withLock { cookies } }
        func setCookie(_ cookie: HTTPCookie) async { lock.withLock { cookies.append(cookie) } }
        func deleteCookie(_ cookie: HTTPCookie) async { lock.withLock { cookies.removeAll { $0.name == cookie.name } } }
    }

    private final class Media: MediaCore, @unchecked Sendable {
        func run(_ job: MediaJob) async throws -> Data {
            guard job.tool == .ffmpeg else { return Data(#"{ "format": { "duration": "1.5" } }"#.utf8) }
            if job.arguments.contains("fail") { throw MediaError("Invalid data found") }
            job.progress?(MediaProgressReport(seconds: 0.5, bytes: 10, speed: 2, frame: 3))
            try await Task.sleep(nanoseconds: 50_000_000)
            job.progress?(MediaProgressReport(seconds: 1.5, bytes: 20, speed: 2, frame: 9))
            return Data()
        }
    }
}

/// A plug-in's storage, on a disk that has no room for "full".
private final class AlmostFull: KeyValueStore {
    private let store: KeyValueStore
    init(_ store: KeyValueStore) { self.store = store }
    func get(_ key: String) -> String? { store.get(key) }
    func set(_ key: String, _ value: String) throws {
        if key == "full" { throw CocoaError(.fileWriteOutOfSpace) }
        try store.set(key, value)
    }
    func remove(_ key: String) throws { try store.remove(key) }
    func keys() -> [String] { store.keys() }
    func clear() throws { try store.clear() }
}
