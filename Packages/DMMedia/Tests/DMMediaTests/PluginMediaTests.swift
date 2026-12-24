import DMCore
import DMMedia
import DMRuntime
import DMTestSupport
import DMWasm
import Foundation
import WAT
import XCTest

/// ffmpeg in the hands of plug-ins: a script's and a daemon's `indium.ffmpeg`, a module's `ffmpeg`, held to the task's
/// folder and to its firewall.
@MainActor
final class PluginMediaTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var registry: PluginRegistry!
    private var engines: [AnyObject] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func install(_ manifest: String, _ files: [String: Data]) throws -> InstalledPlugin {
        let dir = root.appendingPathComponent("src-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, data) in files.merging(["plugin.json": Data(manifest.utf8)], uniquingKeysWith: { $1 }) { try data.write(to: dir.appendingPathComponent(name)) }
        return try registry.install(from: dir, namespace: "local")
    }

    private func context(_ plugin: InstalledPlugin) -> PluginScriptContext {
        PluginScriptContext(plugin: plugin, settings: [:], storage: registry.storage(for: plugin.id), transport: URLSessionTransport.shared, logger: { _, _ in },
                            policy: registry.policy(of: plugin.id), media: FFmpeg())
    }

    private func run(_ plugin: InstalledPlugin, _ name: String) async throws -> DownloadTask {
        let task = DownloadTask(title: name, kind: .file, engine: plugin.engineRef!, entries: [TaskEntry(name: name, request: TaskRequest(url: URL(string: "https://a.test/\(name)")!))])
        coordinator.add(task)
        for _ in 0..<600 {
            if let now = store.task(task.id), [.completed, .failed].contains(now.state) { return now }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw MediaError("timed out")
    }

    private static let film = "'-f', 'lavfi', '-i', 'testsrc=size=160x120:rate=10:duration=2', '-f', 'lavfi', '-i', 'sine=duration=2'"

    func testAScriptMakesAFilmLooksAtItAndIsHeldToItsFolder() async throws {
        try Data("secret".utf8).write(to: root.appendingPathComponent("secret.txt"))
        let plugin = try install(#"{ "id": "film", "name": "F", "version": "1", "type": "task", "engine": { "env": "js", "entry": "engine.js" } }"#, ["engine.js": Data("""
        indium.engine.onStart(async (start) => {
          const name = start.files[0].name, seen = [];
          await indium.ffmpeg([\(Self.film), '-c:v', 'h264_videotoolbox', '-c:a', 'aac', name], { onProgress: (p) => seen.push(p) });
          const { streams, format } = await indium.ffprobe(name);
          const refused = [];
          for (const args of [['-i', '\(root.path)/secret.txt', 'x.txt'], ['-i', '../../../secret.txt', 'x.txt'], ['-i', 'https://elsewhere.test/a.mp4', 'x.mp4'], ['-i', 'tcp://127.0.0.1:9', 'x.mp4']]) {
            try { await indium.ffmpeg(args); refused.push('went through'); } catch (e) { refused.push(e.message); }
          }
          const controller = new AbortController();
          setTimeout(() => controller.abort(), 300);
          try { await indium.ffmpeg(['-f', 'lavfi', '-i', 'testsrc=duration=9000', '-c:v', 'libvpx-vp9', 'long.webm'], { signal: controller.signal }); refused.push('ran on'); } catch (e) { refused.push(e.name); }
          indium.save({ codecs: streams.map((s) => s.codec_name), seconds: Number(format.duration), last: seen[seen.length - 1], refused });
          indium.files([{ path: name, size: indium.fs.size(name), received: indium.fs.size(name) }]);
          indium.state('completed');
        });
        """.utf8)])
        let engine = ScriptEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        engines.append(engine)
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let task = try await run(plugin, "film.mp4")
        XCTAssertEqual(task.state, .completed, task.entries[0].error ?? "")
        XCTAssertEqual(task.engineState?["codecs"], .array([.string("h264"), .string("aac")]))
        XCTAssertEqual(try XCTUnwrap(task.engineState?["seconds"]?.numberValue), 2, accuracy: 0.1)
        XCTAssertEqual(task.engineState?["last"]?["frame"]?.numberValue, 20)
        let refused = (task.engineState?["refused"]?.arrayValue ?? []).compactMap(\.stringValue)
        XCTAssertEqual(refused.count, 5)
        XCTAssertTrue(refused[0].contains("not permitted") && refused[1].contains("not permitted"), "\(refused)")
        XCTAssertTrue(refused[2].contains("firewall") && refused[3].contains("firewall"), "\(refused)")
        XCTAssertEqual(refused[4], "AbortError")
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout.downloadsRoot.appendingPathComponent("film.mp4").path))
    }

    func testAModuleHearsOfItsRunAndAsksForFacts() async throws {
        let make = #"{"op":"ffmpeg","args":["-f","lavfi","-i","testsrc=size=160x120:rate=10:duration=2","-c:v","h264_videotoolbox","m.mp4"]}"#
        let look = #"{"op":"ffprobe","args":["-show_streams","m.mp4"]}"#
        let files = #"{"op":"files","files":[{"path":"m.mp4","size":1,"received":1}]}"#, save = #"{"op":"save","value":"#, done = #"{"op":"state","state":"completed"}"#
        func data(_ at: Int, _ text: String) -> String { "(data (i32.const \(at)) \"\(text.replacingOccurrences(of: "\"", with: "\\\""))\")" }
        let module = try wat2wasm("""
        (module
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 2)
          \(data(0, make)) \(data(512, look)) \(data(768, files)) \(data(1024, done)) \(data(20000, save))
          (func (export "_start")
            (local $len i32)
            (drop (call $next (i32.const 40000) (i32.const 8192)))
            (drop (call $call (i32.const 0) (i32.const \(make.utf8.count)) (i32.const 40000) (i32.const 8192)))
            (block $done
              (loop $wait
                (drop (call $next (i32.const 40000) (i32.const 8192)))
                ;; {"event":"finished", ...}
                (br_if $done (i32.eq (i32.load8_u (i32.const 40010)) (i32.const 102)))
                (br $wait)))
            ;; what ffprobe says is saved as it came
            (local.set $len (call $call (i32.const 512) (i32.const \(look.utf8.count)) (i32.const \(20000 + save.utf8.count)) (i32.const 16000)))
            (i32.store8 (i32.add (i32.const \(20000 + save.utf8.count)) (local.get $len)) (i32.const 125))
            (drop (call $call (i32.const 20000) (i32.add (local.get $len) (i32.const \(save.utf8.count + 1))) (i32.const 40000) (i32.const 8192)))
            (drop (call $call (i32.const 768) (i32.const \(files.utf8.count)) (i32.const 40000) (i32.const 8192)))
            (drop (call $call (i32.const 1024) (i32.const \(done.utf8.count)) (i32.const 40000) (i32.const 8192)))))
        """)
        let plugin = try install(#"{ "id": "wasmfilm", "name": "W", "version": "1", "type": "task", "engine": { "env": "wasm", "entry": "m.wasm" } }"#, ["m.wasm": Data(module)])
        let engine = WasmEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        engines.append(engine)
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let task = try await run(plugin, "m.mp4")
        XCTAssertEqual(task.state, .completed, task.entries[0].error ?? "")
        XCTAssertEqual(task.engineState?["streams"]?.arrayValue?.first?["codec_name"]?.stringValue, "h264")
    }

    func testConversionsKeepWhatIsRightAlready() async throws {
        let core = FFmpeg(), folder = root!
        try await core.run(MediaJob(["-f", "lavfi", "-i", "testsrc=size=320x180:rate=10:duration=2", "-f", "lavfi", "-i", "sine=duration=2", "-c:v", "hevc_videotoolbox", "-c:a", "aac", "a.mkv"], in: folder))
        for (wanted, codecs) in [(MediaConversion(format: "mp4"), ["h264", "aac"]), (MediaConversion(format: "mp4", video: "hevc"), ["hevc", "aac"]), (MediaConversion(format: "webm", video: "vp8", audio: "opus"), ["vp8", "opus"]),
                                 (MediaConversion(format: "mp3"), ["mp3"]), (MediaConversion(format: "m4a", audio: "alac"), ["alac"]), (MediaConversion(format: "mkv", video: "copy", audio: "copy"), ["hevc", "aac"])] {
            let output = folder.appendingPathComponent("out-\(codecs.joined()).\(wanted.format)")
            let lines = Lines()
            try await core.convert(folder.appendingPathComponent("a.mkv"), to: output, wanted, log: { line, _ in lines.add(line) })
            let made = try await core.run(MediaJob(["-v", "error", "-show_entries", "stream=codec_name,codec_tag_string", "-of", "csv=p=0", output.lastPathComponent], tool: .ffprobe, in: folder))
            let rows = String(decoding: made, as: UTF8.self).split(separator: "\n").map { $0.split(separator: ",") }
            XCTAssertEqual(rows.map { String($0[0]) }, codecs, "\(wanted)")
            if wanted.format == "mp4", codecs[0] == "hevc" {
                XCTAssertEqual(rows[0][1], "hvc1")
                XCTAssertTrue(lines.all.contains { $0.contains("(copy)") }, "nothing is encoded again: " + lines.all.joined(separator: "\n"))
            }
        }
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    var all: [String] { lock.withLock { list } }
    func add(_ line: String) { lock.withLock { list.append(line) } }
}
