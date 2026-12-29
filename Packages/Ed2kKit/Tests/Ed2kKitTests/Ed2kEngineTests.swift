import CFirewall
#if canImport(CommonCrypto)
import CommonCrypto
#endif
import DMCore
import XCTest
@testable import Ed2kKit

/// njMule's engine behind Ed2kEngine, on this Mac alone: nothing here connects to the networks. With INDIUM_NJMULE (the
/// desktop program, built from the same source) a file is downloaded from a second one.
@MainActor
final class Ed2kEngineTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var engine: Ed2kEngine!
    private var peer: Process?

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ed2k-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        // Neither servers nor Kad: only what is on this Mac may be reached.
        Firewall.shared.apply(FirewallRules(packets: [.init(endpoints: [FirewallEndpoint("127.0.0.0/8")!], action: .allow), .init(endpoints: [FirewallEndpoint("*")!])]))
        var settings = Ed2kSettings()
        settings.kad = false
        settings.filterLAN = false
        settings.port = Int.random(in: 30000..<50000)
        engine = Ed2kEngine(store: store, layout: layout, settings: settings)
    }

    override func tearDown() async throws {
        engine.enterBackground()
        await Ed2kSession.shared.finished()
        peer?.terminate()
        Firewall.shared.apply(FirewallRules())
        try? FileManager.default.removeItem(at: root)
    }

    private func link(_ data: Data, _ name: String) -> String {
        let hash = md4(data) // under 9.28 MB: one part
        return "ed2k://|file|\(name)|\(data.count)|\(hash.map { String(format: "%02X", $0) }.joined())|/"
    }

    private func add(_ link: String, rules: [FirewallRules] = []) throws -> UUID {
        let parsed = try XCTUnwrap(Ed2kLink(link))
        let entry = TaskEntry(name: parsed.name, request: TaskRequest(url: parsed.url), expectedBytes: parsed.size)
        var task = DownloadTask(title: parsed.name, kind: .file, engine: .ed2k, entries: [entry])
        if let first = rules.first { task.hold(to: first) }
        store.add(task)
        engine.start(task.id)
        return task.id
    }

    private func wait(_ what: String, _ seconds: Double = 20, _ done: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while await !done() {
            guard Date() < deadline else { let left = await downloads(); return XCTFail("timed out: \(what) \(left)") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func downloads() async -> [Ed2kDownload] { await Ed2kSession.shared.status()?.downloads ?? [] }

    func testLinksKeepWhatURLsCannotSay() throws {
        let text = "ed2k://|file|\u{7B2C} 3 \u{96C6}%20[720p].mkv|734003200|31D6CFE0D16AE931B73C59D7E0C089C0|h=ABC|/|sources,1.2.3.4:4662|/"
        let link = try XCTUnwrap(Ed2kLink(text))
        XCTAssertEqual([link.name, link.hash, link.text], ["\u{7B2C} 3 \u{96C6} [720p].mkv", "31d6cfe0d16ae931b73c59d7e0c089c0", text])
        XCTAssertEqual(link.size, 734_003_200)
        XCTAssertEqual(link.url.scheme, "ed2k")
        XCTAssertEqual(Ed2kLink(link.url), link)
        XCTAssertEqual(LinkText.text(of: link.url), text)
        let coordinator = TaskCoordinator(store: store, layout: layout, declarations: EngineDeclaration.builtins + [.ed2k])
        XCTAssertEqual(FileNames.name(from: link.url), link.name)
        XCTAssertEqual(LinkText.file(of: link.url)?.size, link.size)
        var request = TaskRequest(url: URL(string: "https://a.test/")!)
        XCTAssertTrue(request.set(.url, to: text))
        XCTAssertEqual(request.text(of: .url), text)
        XCTAssertEqual(try JSONDecoder().decode(TaskRequest.self, from: JSONEncoder().encode(request)), request)
        XCTAssertEqual(coordinator.selector.candidates(for: [request]).map(\.ref), [.ed2k])
        // As a browser hands it on.
        XCTAssertEqual(Ed2kLink("ed2k://%7Cfile%7Ca.bin%7C5%7C31D6CFE0D16AE931B73C59D7E0C089C0%7C/")?.name, "a.bin")
        XCTAssertEqual(LinkText.url("ed2k://%7Cfile%7Ca.bin%7C5%7C31D6CFE0D16AE931B73C59D7E0C089C0%7C/").flatMap(Ed2kLink.init)?.name, "a.bin")
        XCTAssertEqual(coordinator.selector.candidates(forFile: "a.emulecollection").map(\.ref), [.ed2k])
        for bad in ["ed2k://|server|1.2.3.4|4661|/", "ed2k://|file|a|0|31D6CFE0D16AE931B73C59D7E0C089C0|/", "ed2k://|file|a|5|31D6|/", "https://a.test/"] {
            XCTAssertNil(Ed2kLink(bad), bad)
        }
    }

    func testATaskRunsPausesGoesOnAndLeaves() async throws {
        let one = link(Data("one".utf8), "one.bin"), task = try add(one)
        try await wait("added") { await downloads().map(\.name) == ["one.bin"] }
        XCTAssertEqual(store.task(task)?.state, .downloading)
        XCTAssertEqual(store.task(task)?.expectedBytes, 3)
        let twice = try add(one)
        XCTAssertEqual(store.task(twice)?.state, .failed, "one task for a file")
        engine.cancel(twice, deleteFiles: true)
        try await Task.sleep(nanoseconds: 500_000_000)
        let kept = await downloads()
        XCTAssertEqual(kept.map(\.name), ["one.bin"], "the first one keeps what it has")
        engine.pause(task)
        XCTAssertEqual(store.task(task)?.state, .paused)
        try await wait("stopped") { await downloads().map(\.status) == ["stopped"] }
        engine.start(task)
        try await wait("going on") { await downloads().map(\.status) == ["downloading"] }
        // The app leaves: the engine ends, and knows the file afterwards.
        engine.enterBackground()
        XCTAssertEqual(store.task(task)?.state, .needsForeground)
        await Ed2kSession.shared.finished()
        let ended = await Ed2kSession.shared.status()
        XCTAssertNil(ended)
        engine.enterForeground()
        XCTAssertEqual(store.task(task)?.state, .needsForeground, "it waits to be started")
        engine.start(task)
        try await wait("back") { await downloads().map(\.status) == ["downloading"] }
        engine.cancel(task, deleteFiles: true)
        XCTAssertNil(store.task(task))
        try await wait("gone") { await downloads().isEmpty }
        // Kept for some seconds, in case it was a mistake.
        try await wait("its parts too", 40) {
            FileManager.default.enumerator(atPath: layout.supportRoot.appendingPathComponent("Ed2k/temp").path)?.allObjects.contains { ($0 as? String)?.contains(".part") == true } == false
        }
    }

    /// A mistake in the engine (a Rust panic) ends the engine, not the app, and it can be started again.
    func testAMistakeInTheEngineEndsOnlyTheEngine() async throws {
        var said: [String] = []
        engine.onBroken = { said.append($0) }
        let task = try add(link(Data("one".utf8), "one.bin"))
        try await wait("added") { await downloads().map(\.name) == ["one.bin"] }
        await Ed2kSession.shared.breakIt()
        try await wait("heard of") { !said.isEmpty }
        XCTAssertTrue(said.first?.hasPrefix("asked to (src/lib.rs:") == true, "\(said)")
        XCTAssertEqual(store.task(task)?.state, .failed)
        await Ed2kSession.shared.finished()
        let ended = await Ed2kSession.shared.status()
        XCTAssertNil(ended)
        store.update(task) { $0.goOn() }
        engine.start(task)
        try await wait("going on") { await downloads().map(\.status) == ["downloading"] }
        XCTAssertEqual(store.task(task)?.state, .downloading)
    }

    /// A list of files: as text, and as eMule writes it.
    func testACollectionIsAListOfFiles() async throws {
        let names = ["\u{7B2C}\u{4E00}.mkv", "100% | b.bin"], hash = "31D6CFE0D16AE931B73C59D7E0C089C0", other = "00112233445566778899AABBCCDDEEFF"
        let text = Data("# mine\r\ned2k://|file|a.bin|5|\(hash)|/\r\nhttps://a.test/\r\ned2k://|file|again.bin|5|\(hash)|/\r\ned2k://|file|b.bin|6|\(other)|/\r\n".utf8)
        let list = try XCTUnwrap(Ed2kCollection(text))
        XCTAssertEqual(list.links.map(\.name), ["a.bin", "b.bin"], "one file once")
        XCTAssertNil(list.name)
        XCTAssertNil(Ed2kCollection(Data("hello".utf8)))
        XCTAssertNil(Ed2kCollection(Data([0xFF, 0xFE, 0x00])))

        func number(_ value: UInt64, _ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }) }
        func string(_ id: UInt8, _ value: String) -> Data {
            let bytes = Data(value.utf8)
            return bytes.count <= 16 ? Data([0x80 | 0x10 + UInt8(bytes.count), id]) + bytes : Data([0x82, id]) + number(UInt64(bytes.count), 2) + bytes
        }
        var data = number(2, 4) + number(3, 4)
        data += string(0x01, "My \u{6E05}\u{55AE}") + string(0x31, "somebody whose name is long")
        data += Data([0x07]) + number(1, 2) + Data([0x32]) + number(4, 4) + Data([1, 2, 3, 4]) // the author's key, in the old form
        data += number(2, 4)
        data += number(4, 4) + Data([0x81, 0x28]) + Data(hex: hash)! + Data([0x83, 0x02]) + number(734_003_200, 4) + string(0x01, names[0]) + Data([0x89, 0xF7, 5])
        data += number(3, 4) + Data([0x81, 0x28]) + Data(hex: other)! + Data([0x8B, 0x02]) + number(5_000_000_000, 8) + string(0x01, names[1])
        let binary = try XCTUnwrap(Ed2kCollection(data + Data(repeating: 9, count: 128)))
        XCTAssertEqual(binary.name, "My \u{6E05}\u{55AE}")
        XCTAssertEqual(binary.links.map(\.name), [names[0], "100% _ b.bin"])
        XCTAssertEqual(binary.links.map(\.size), [734_003_200, 5_000_000_000])
        XCTAssertEqual(binary.links.map(\.hash), [hash.lowercased(), other.lowercased()])

        // Picked by the user: the files to choose from.
        let file = root.appendingPathComponent("in/list.emulecollection")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file)
        let coordinator = TaskCoordinator(store: store, layout: layout, declarations: EngineDeclaration.builtins + [.ed2k])
        coordinator.register(engine)
        let plan = try await coordinator.workOut(EngineOffer(PickedFile(file, engine: .ed2k)))
        XCTAssertEqual(plan.engine, .ed2k)
        XCTAssertEqual(plan.answer.name, "list")
        XCTAssertEqual(plan.answer.files?.map(\.size), [5, 6])
        try Data("nothing".utf8).write(to: file)
        do { _ = try await coordinator.workOut(EngineOffer(PickedFile(file, engine: .ed2k))); XCTFail("no links") } catch {}
    }

    /// Several links in one task: so many at once, what plays first; each stops, goes on and leaves by itself.
    func testATaskOfSeveralFiles() async throws {
        let links = (0..<4).map { link(Data("file \($0)".utf8), "\($0).bin") }
        let coordinator = TaskCoordinator(store: store, layout: layout, declarations: EngineDeclaration.builtins + [.ed2k])
        coordinator.filesPerTask = 2
        coordinator.register(engine)
        let lines = links.map { (plan: EnginePlan(.ed2k, EngineOffer(TaskRequest(url: Ed2kLink($0)!.url))), keep: Set<Int>?.none) }
        let new = try NewTask(lines, folder: "Four", source: TaskSource()), id = new.task.id
        try coordinator.add(new)
        func states() -> [TaskState] { store.task(id)?.entries.map(\.state) ?? [] }
        XCTAssertEqual(states(), [.downloading, .downloading, .queued, .queued])
        XCTAssertEqual(store.task(id)?.folderName, "Four")
        try await wait("two are added") { await Set(downloads().map(\.name)) == ["0.bin", "1.bin"] }
        // What plays does not wait.
        let last = try XCTUnwrap(store.task(id)?.entries.last?.id)
        engine.priority(id, [WantedFile(entry: last, path: "3.bin", rank: 1)])
        XCTAssertEqual(states(), [.downloading, .downloading, .queued, .downloading])
        engine.priority(id, [])
        coordinator.deleteFiles([try XCTUnwrap(store.task(id)?.entries.first?.id)], of: id)
        try await wait("it left") { await Set(downloads().map(\.name)) == ["1.bin", "3.bin"] }
        XCTAssertEqual(states(), [.downloading, .queued, .downloading])
        coordinator.filesPerTask = 0
        XCTAssertEqual(states(), [.downloading, .downloading, .downloading])
        try await wait("all") { await Set(downloads().filter { $0.status == "downloading" }.map(\.name)) == ["1.bin", "2.bin", "3.bin"] }
        coordinator.pause(id)
        XCTAssertEqual(states(), [.paused, .paused, .paused])
        try await wait("all stopped") { await Set(downloads().map(\.status)) == ["stopped"] }
        coordinator.filesPerTask = 2
        coordinator.resume(id)
        XCTAssertEqual(states(), [.downloading, .downloading, .queued])
        engine.enterBackground()
        XCTAssertEqual(states(), [.needsForeground, .needsForeground, .needsForeground])
        await Ed2kSession.shared.finished()
        engine.enterForeground()
        engine.start(id)
        XCTAssertEqual(states(), [.downloading, .downloading, .queued])
        coordinator.delete(id, deleteFiles: true)
        try await wait("gone") { await downloads().isEmpty }
    }

    /// A peer one task may not have, another task may: asked before it becomes a source.
    func testEachFileKeepsToItsOwnRules() async throws {
        let held = Data("held".utf8), free = Data("free".utf8)
        let rules = FirewallRules(packets: [.init(endpoints: [FirewallEndpoint("127.0.0.1:4662")!])])
        let one = try add(link(held, "held.bin"), rules: [rules]), two = try add(link(free, "free.bin"))
        try await wait("both added") { await downloads().count == 2 }
        func source(_ data: Data, _ address: String) async -> Bool { await Ed2kSession.shared.addSource(Ed2kLink(link(data, "x"))!.hashBytes, address) }
        var ok = await source(held, "127.0.0.1:4662"); XCTAssertFalse(ok)
        ok = await source(held, "127.0.0.1:4663"); XCTAssertTrue(ok, "another port is another matter")
        ok = await source(free, "127.0.0.1:4662"); XCTAssertTrue(ok)
        var descriptor = try XCTUnwrap(store.task(one)?.descriptor)
        descriptor.firewall = nil
        engine.update(one, .descriptor(descriptor))
        try await wait("the rules are gone") { await source(held, "127.0.0.1:4662") }
        XCTAssertNotNil(store.task(two))
    }

    /// The engine opens its files through the gate: only in the folder it was given.
    func testItsFilesStayInItsFolder() async throws {
        _ = try add(link(Data("one".utf8), "one.bin"))
        try await wait("added") { await downloads().count == 1 }
        let folder = layout.supportRoot.appendingPathComponent("Ed2k")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("config").path))
        // A link in its place: the next start may not follow it.
        engine.enterBackground()
        await Ed2kSession.shared.finished()
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.moveItem(at: folder.appendingPathComponent("config"), to: outside)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("config"), withDestinationURL: outside)
        let before = try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted()
        engine.enterForeground()
        engine.start(try XCTUnwrap(store.tasks.first?.id))
        try await wait("it does not start") { store.tasks.first?.state == .failed }
        XCTAssertTrue(store.tasks.first?.entries.first?.error?.contains("The ed2k engine couldn't start") == true, store.tasks.first?.entries.first?.error ?? "")
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted(), before)
    }

    func testAFileFromASecondOne() async throws {
        guard let program = ProcessInfo.processInfo.environment["INDIUM_NJMULE"] else { throw XCTSkip("set INDIUM_NJMULE to the njmule program") }
        let shared = root.appendingPathComponent("shared"), config = root.appendingPathComponent("peer/config")
        for dir in [shared, config] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let data = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })
        try data.write(to: shared.appendingPathComponent("\u{5206}\u{4EAB}.bin"))
        let port = Int.random(in: 20000..<30000)
        try Data("net.tcpPort=\(port)\nnet.udpPort=\(port)\nnet.upnp=false\nupdate.mode=OFF\nnet.autoConnect=false\nnet.kad.enabled=false\nsecurity.filterLan=false\ngeo.countries=false\n".utf8)
            .write(to: config.appendingPathComponent("njmule.properties"))
        let process = Process(), log = Pipe()
        let words = [program, "--config-dir", root.appendingPathComponent("peer").path, "--share", shared.path, "--log-level", "DEBUG"]
        #if os(macOS)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", "(version 1)(allow default)(deny network*)(allow network* (local ip \"localhost:*\"))(allow network* (remote ip \"localhost:*\"))(allow network-bind)"] + words
        #else
        // LinuxApp/test/peer.c, which goes nowhere by itself.
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = Array(words.dropFirst())
        #endif
        process.standardOutput = log
        process.standardError = log
        try process.run()
        peer = process
        try await Task.sleep(nanoseconds: 4_000_000_000)
        let task = try add(link(data, "\u{5206}\u{4EAB}.bin"))
        try await wait("done", 90) {
            _ = await Ed2kSession.shared.addSource(Ed2kLink(link(data, "x"))!.hashBytes, "127.0.0.1:\(port)")
            return store.task(task)?.state == .completed
        }
        XCTAssertEqual(try? Data(contentsOf: layout.downloadsRoot.appendingPathComponent("\u{5206}\u{4EAB}.bin")), data)
        try await wait("off its list") { await downloads().isEmpty }
        if store.task(task)?.state != .completed {
            process.terminate()
            print(String(decoding: log.fileHandleForReading.readDataToEndOfFile().suffix(4000), as: UTF8.self))
        }
    }
}

#if canImport(CommonCrypto)
private func md4(_ data: Data) -> [UInt8] {
    var hash = [UInt8](repeating: 0, count: 16)
    _ = data.withUnsafeBytes { CC_MD4($0.baseAddress, CC_LONG(data.count), &hash) }
    return hash
}
#else
/// RFC 1320: no library has it any more.
private func md4(_ data: Data) -> [UInt8] {
    var state: [UInt32] = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476]
    let bytes = [UInt8](data) + [0x80] + [UInt8](repeating: 0, count: (119 - data.count % 64) % 64) + (0..<8).map { UInt8(truncatingIfNeeded: (data.count * 8) >> ($0 * 8)) }
    let order: [[Int]] = [Array(0..<16), [0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15], [0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15]]
    let turns: [[UInt32]] = [[3, 7, 11, 19], [3, 5, 9, 13], [3, 9, 11, 15]], plus: [UInt32] = [0, 0x5a827999, 0x6ed9eba1]
    for block in stride(from: 0, to: bytes.count, by: 64) {
        let words = (0..<16).map { i in (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[block + i * 4 + $1]) << UInt32($1 * 8) } }
        var now = state
        for round in 0..<3 {
            for (step, word) in order[round].enumerated() {
                let (b, c, d) = (now[1], now[2], now[3])
                let mixed = round == 0 ? (b & c) | (~b & d) : round == 1 ? (b & c) | (b & d) | (c & d) : b ^ c ^ d
                let sum = now[0] &+ mixed &+ words[word] &+ plus[round], by = turns[round][step % 4]
                now = [d, (sum << by) | (sum >> (32 - by)), b, c]
            }
        }
        state = zip(state, now).map { $0 &+ $1 }
    }
    return state.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> UInt32($0 * 8)) } }
}
#endif
