import DMCore
@testable import DMRuntime
import XCTest

/// A plugin's interface sends a create-task request to another plugin's engine.
@MainActor
final class EngineAdmissionTests: XCTestCase {
    private var root: URL!
    private var registry: PluginRegistry!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("admit-\(UUID().uuidString)")
        registry = PluginRegistry(layout: StorageLayout(downloadsRoot: root.appendingPathComponent("d"), supportRoot: root.appendingPathComponent("s")),
                                  builtinDirectory: nil)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func install(_ id: String, _ areas: String, namespace: String = "local", type: String = "task") throws -> InstalledPlugin {
        let dir = root.appendingPathComponent("src/\(namespace)-\(id)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{ "id": "\#(id)", "name": "\#(id)", "version": "1", "type": "\#(type)", \#(areas) }"#.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data().write(to: dir.appendingPathComponent("a.js"))
        return try registry.install(from: dir, namespace: namespace)
    }

    private func proposal(_ plugin: InstalledPlugin, _ engine: String?) -> PluginTaskProposal {
        let request = TaskRequest(url: URL(string: "https://a.test/x")!, headers: ["Cookie": "sid=1", "authorization": "x", "Referer": "https://a.test/"],
                                  cookies: TaskRequest.jar)
        return PluginTaskProposal(plugin: plugin, files: [ResolvedFile(name: "x", request: request)], engine: engine, folder: false)
    }

    /// "the Task logic declares the parameters it takes": nothing else is shown, and nothing else reaches it.
    func testAnEngineDefinesWhatItTakes() throws {
        let own = try install("own", #""engine": { "env": "js", "entry": "a.js", "parameters": ["headers"] }, "operation": { "env": "js", "entry": "a.js" }"#)
        XCTAssertEqual(EngineDeclaration.plugin(own)?.forms.map { $0.parameters.map(\.name) }, [["url", "headers"]])
        var given = proposal(own, own.id)
        given.files[0].request.method = "POST"
        given.files[0].request.body = "x"
        let request = try given.admitted(by: registry).files[0].request
        XCTAssertEqual(request, TaskRequest(url: URL(string: "https://a.test/x")!, headers: ["authorization": "x", "Referer": "https://a.test/"]))
        let all = try install("all", #""engine": { "env": "js", "entry": "a.js" }"#)
        XCTAssertEqual(EngineDeclaration.plugin(all)?.forms, [.request])
        let daemon = try registry.install(from: {
            let dir = root.appendingPathComponent("src/daemon")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(#"{ "id": "d", "name": "d", "version": "1", "type": "daemon", "runtime": { "env": "js", "entry": "a.js", "parameters": ["firewall"] } }"#.utf8)
                .write(to: dir.appendingPathComponent("plugin.json"))
            try Data().write(to: dir.appendingPathComponent("a.js"))
            return dir
        }(), namespace: "local")
        XCTAssertEqual(daemon.engineForm, .link)
        for parameters in ["", #", "parameters": ["headers"]"#] {
            XCTAssertThrowsError(try install("careless", #""runtime": { "env": "js", "entry": "a.js"\#(parameters) }"#, type: "daemon"), "it does not say it keeps to a task's rules")
        }
        XCTAssertThrowsError(try install("typo", #""engine": { "env": "js", "entry": "a.js", "parameters": ["header"] }"#))
    }

    func testAnotherPluginsEngineIsDeclaredAndGetsNoLogin() throws {
        let engine = #""engine": { "env": "js", "entry": "a.js" }"#
        let unpack = try install("unpack", engine), official = try install("unpack", engine, namespace: "official")
        let page = try install("page", #""operation": { "env": "js", "entry": "a.js", "permissions": { "engines": ["unpack", "gone"] } }, \#(engine)"#)
        for name in ["unpack", "local/unpack"] {
            let admitted = try proposal(page, name).admitted(by: registry)
            XCTAssertEqual(admitted.engine, unpack.id, "its own source first")
            let request = admitted.files[0].request
            XCTAssertNil(request.cookies)
            XCTAssertEqual(request.headers, ["Referer": "https://a.test/"])
        }
        XCTAssertEqual(try proposal(page, "official/unpack").admitted(by: registry).engine, official.id)
        // Its own and the built-in ones as before, with the login.
        for name in [nil, page.id, "builtin/http"] as [String?] {
            let same = try proposal(page, name).admitted(by: registry)
            XCTAssertEqual(same.engine, name)
            XCTAssertEqual(same.files[0].request.cookies, TaskRequest.jar)
        }
        XCTAssertThrowsError(try proposal(page, "gone").admitted(by: registry)) { XCTAssertTrue($0.localizedDescription.contains("Install and enable"), $0.localizedDescription) }
        // Not declared; turned off.
        let other = try install("other", #""operation": { "env": "js", "entry": "a.js" }"#)
        XCTAssertThrowsError(try proposal(other, "unpack").admitted(by: registry)) { XCTAssertTrue($0.localizedDescription.contains("doesn't declare"), $0.localizedDescription) }
        registry.setEnabled(unpack.id, false)
        XCTAssertEqual(try proposal(page, "unpack").admitted(by: registry).engine, official.id)
        registry.setEnabled(official.id, false)
        XCTAssertThrowsError(try proposal(page, "unpack").admitted(by: registry))
    }
}
