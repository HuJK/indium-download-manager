@testable import DMCore
@testable import DMRuntime
import DMTestSupport
import DMWasm
import Foundation
import XCTest

/// `indium.net`: the sockets of scripts (WinterTC's `connect`, and what goes beyond it).
@MainActor
final class SocketTests: XCTestCase {
    override class func setUp() { Engines.chosen }

    private var root: URL!
    private var server: TestHTTPServer!
    static let body = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sockets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        server = try TestHTTPServer { .init(body: $0.path == "/echo" ? $0.body : Self.body) }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// Runs a script that has these sockets, in a daemon's own folder; what its function gives back.
    private func run(_ script: String, sockets: [String] = ["tcp"], network: [String] = ["127.0.0.1"], timeout: TimeInterval = 20) async throws -> JSHostValue {
        let plugin = root.appendingPathComponent("plugin")
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try Data("indium.operation.onRequest(async () => { \(script) });".utf8).write(to: plugin.appendingPathComponent("d.js"))
        let area = PluginArea(env: "js", entry: "d.js", permissions: AreaPermissions(network: network.map { HostPattern($0) }, sockets: sockets))
        let manifest = PluginManifest(id: "s", name: "S", version: "1", type: .daemon, runtime: area)
        let installed = InstalledPlugin(id: "local/s", namespace: "local", manifest: manifest, directory: plugin, builtin: false)
        let store = TaskStore(fileURL: root.appendingPathComponent("tasks.json"))
        let context = PluginScriptContext(plugin: installed, settings: [:], storage: MemoryKeyValueStore(),
                                          logger: .none, sockets: HostSockets())
        let engine = PluginDaemonEngine(plugin: installed, ref: installed.engineRef!, store: store, dataFolder: root.appendingPathComponent("data")) { context }
        engine.requestTimeout = timeout
        defer { engine.shutDown() }
        let answer = await engine.request(PluginHTTPRequest(path: "/api/x"))
        XCTAssertEqual(answer.status, 200, String(decoding: answer.body, as: UTF8.self))
        return try JSHostValue.parse(answer.body)
    }

    func testStreams() async throws {
        let value = try await run("""
        const socket = indium.net.connect('127.0.0.1:\(server.port)', { allowHalfOpen: true });
        const { remoteAddress } = await socket.opened;
        const writer = socket.writable.getWriter();
        writer.write('POST /echo HTTP/1.0\\r\\nContent-Length: 5\\r\\n\\r\\n');
        writer.write(new Uint8Array([104, 101, 108, 108, 111]));
        await writer.close();
        let text = '';
        for await (const chunk of socket.readable) text += new TextDecoder().decode(chunk);
        await socket.closed;
        const late = await writer.write('x').then(() => null, (e) => e.name);
        return { remoteAddress, got: text.split('\\r\\n\\r\\n')[1], late };
        """)
        XCTAssertEqual(value, ["remoteAddress": .string("127.0.0.1:\(server.port)"), "got": "hello", "late": "TypeError"])
    }

    /// Large things go to a file without a detour, and from one.
    func testFiles() async throws {
        let value = try await run("""
        const open = async (request) => {
          const socket = indium.net.connect('127.0.0.1:\(server.port)', { allowHalfOpen: true }), writer = socket.writable.getWriter();
          await writer.write(request);
          writer.releaseLock();
          return socket;
        };
        const socket = await open('GET /big HTTP/1.0\\r\\n\\r\\n');
        let told = 0;
        const bytes = await socket.save('sub/answer', { onProgress: (n) => { told = n; } });
        const size = indium.fs.size('sub/answer'), head = size - \(Self.body.count);
        const back = await open('POST /echo HTTP/1.0\\r\\nContent-Length: 1000\\r\\n\\r\\n');
        const sent = await back.sendFile('sub/answer', { offset: head, length: 1000 });
        const again = await back.save('echo');
        const outside = await (await open('GET /big HTTP/1.0\\r\\n\\r\\n')).save('../x').then(() => null, (e) => e.message);
        return { same: bytes === size && told === size, sent, last: indium.fs.readBase64('echo', again - 1000, 1000), outside: outside !== null };
        """)
        XCTAssertEqual(value["same"], true)
        XCTAssertEqual(value["sent"], 1000)
        XCTAssertEqual(value["last"]?.stringValue, Self.body.prefix(1000).base64EncodedString())
        XCTAssertEqual(value["outside"], true)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("data/sub/answer")).suffix(Self.body.count), Self.body)
    }

    func testListeningAndDatagrams() async throws {
        let value = try await run("""
        const server = await indium.net.listen({ hostname: '127.0.0.1' });
        const client = indium.net.connect({ hostname: '127.0.0.1', port: server.port });
        const peer = await server.accept();
        await peer.writable.getWriter().write('hi');
        const { value } = await client.readable.getReader().read();
        await client.close();
        const a = await indium.net.bind({ hostname: '127.0.0.1' }), b = await indium.net.bind({ hostname: '127.0.0.1' });
        await a.send('ping', '127.0.0.1:' + b.port);
        const got = await b.receive();
        await b.send('pong', { hostname: got.address, port: got.port });
        const back = await a.receive();
        return { hi: new TextDecoder().decode(value), ping: new TextDecoder().decode(got.data), from: got.port === a.port, pong: new TextDecoder().decode(back.data) };
        """, sockets: ["tcp", "udp", "listen"])
        XCTAssertEqual(value, ["hi": "hi", "ping": "ping", "from": true, "pong": "pong"])
    }

    /// Only what is declared, and only where the firewall lets it.
    func testTheFirewall() async throws {
        let open = "return indium.net.connect('127.0.0.1:\(server.port)').opened.then(() => 'open', (e) => e.name);"
        var value = try await run(open)
        XCTAssertEqual(value, "open")
        value = try await run(open, sockets: [])
        XCTAssertEqual(value, "NotAllowedError")
        value = try await run(open, sockets: ["udp"])
        XCTAssertEqual(value, "NotAllowedError")
        value = try await run(open, network: ["a.test"])
        XCTAssertEqual(value, "NotAllowedError")
        value = try await run("return indium.net.listen().then(() => 'open', (e) => e.name);")
        XCTAssertEqual(value, "NotAllowedError")
    }

    /// A certificate nobody the system trusts has signed: no connection.
    func testTLSAsksTheSystem() async throws {
        let (port, tls) = try Self.untrusted(in: root)
        defer { tls.terminate() }
        var value: JSHostValue = .null
        for _ in 0..<50 {
            value = try await self.run("""
            return indium.net.connect('127.0.0.1:\(port)', { secureTransport: 'on', sni: 'localhost' }).opened.then(() => 'open', (e) => e.name + ' ' + e.message);
            """)
            if value.stringValue?.contains("refused") != true { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(value.stringValue?.hasPrefix("NetworkError") == true && value.stringValue?.lowercased().contains("certificate") == true, value.jsonString)
    }

    /// A TLS server with a certificate of its own making.
    static func untrusted(in folder: URL) throws -> (port: Int, process: Process) {
        func run(_ arguments: [String]) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.currentDirectoryURL = folder
            (process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
            process.standardInput = Pipe()
            try process.run()
            return process
        }
        try run(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "k.pem", "-out", "c.pem", "-days", "1", "-subj", "/CN=localhost"]).waitUntilExit()
        let port = Int.random(in: 20000..<40000)
        return (port, try run(["s_server", "-accept", "\(port)", "-key", "k.pem", "-cert", "c.pem", "-www"]))
    }

    /// INDIUM_ONLINE=1: a real site, at once and after STARTTLS.
    func testTLSWithARealSite() async throws {
        guard ProcessInfo.processInfo.environment["INDIUM_ONLINE"] != nil else { throw XCTSkip("needs the network") }
        let value = try await run("""
        const ask = async (socket) => {
          await socket.writable.getWriter().write('HEAD / HTTP/1.1\\r\\nHost: example.com\\r\\nConnection: close\\r\\n\\r\\n');
          const { value } = await socket.readable.getReader().read();
          return new TextDecoder().decode(value).slice(0, 12);
        };
        return [await ask(indium.net.connect('example.com:443', { secureTransport: 'on' })),
                await ask(indium.net.connect('example.com:443', { secureTransport: 'starttls' }).startTls())];
        """, network: ["example.com"])
        XCTAssertEqual(value, ["HTTP/1.1 200", "HTTP/1.1 200"])
    }
}
