#if INDIUM_TESTS
import CIndiumAndroid
import DMCore
import DMCurl
import DMRuntime
import DMTestSupport
import Foundation

/// What is done with files, in a folder the user picked before (files.c): the system's calls one by one, compared with a folder the
/// app may use by itself; Foundation; the shared cases of the download engine; the same plug-in as a script, a component and a
/// container (DMKit's Tests/ProgramTests/Probe). Each says in the log how it went.
extension Bridge {
    /// - Parameters:
    ///   - kind: "shared" for a folder in the phone's storage, "card" for one on a card or a stick (Content.kt).
    ///   - only: one of the engine's cases, and nothing else.
    func testFiles(in kind: String, only: String? = nil) {
        guard let folder = model.coordinator.layout?.places.paths.first(where: { $0.contains("/Folders/\(kind)-") }) else { return Kotlin.log("file case: FAILED no folder was picked\nfile case: end", error: true) }
        Kotlin.log("file case: in \(URL(fileURLWithPath: folder).lastPathComponent)")
        Task {
            // (Somebody else made them, or the test is not where it should be.)
            guard ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).contains("theirs.txt") else { return Kotlin.log("file case: FAILED theirs.txt is not there\nfile case: end", error: true) }
            let before = Result { try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0 != ".indium" }.sorted() }
            if only == nil {
                await report("the system's calls") { try await compareCalls(in: folder) }
                await report("Foundation") { try await Task.detached { try useFoundation(in: folder) }.value }
                let probes = model.coordinator.layout!.supportRoot.deletingLastPathComponent().appendingPathComponent("probe")
                for kind in ((try? FileManager.default.contentsOfDirectory(atPath: probes.path)) ?? []).sorted() {
                    await report("a plug-in in \(kind)") { try await runProbe(probes.appendingPathComponent(kind), in: URL(fileURLWithPath: folder)) }
                }
            }
            // The cases make their folders where temporary files go.
            let temporary = ProcessInfo.processInfo.environment["TMPDIR"]
            setenv("TMPDIR", folder, 1)
            defer { if let temporary { setenv("TMPDIR", temporary, 1) } }
            let cases = EngineCases(transport: CurlTransport())
            let all: [(String, () async throws -> Void)] = [
                ("downloads", cases.downloadsFilesAndReportsHTTPErrors), ("more files", cases.addsFilesToAFolderTask), ("the server's name", cases.followsRedirectsAndUsesTheSuggestedName),
                ("pause", cases.pausesAndResumesWithRange), ("read while it comes", cases.readsWhatIsPlayed), ("wanted first", cases.fetchesWhatIsWantedFirst),
                ("parts left out", cases.resumesWithPartsLeftOut), ("a lost connection", cases.goesOnAfterALostConnection), ("a changed file", cases.changedFileStartsOver),
                ("after a restart", cases.resumesAfterARestart), ("cancel", cases.cancelRemovesPartialFiles), ("files of a task", cases.limitsTheFilesOfATask),
            ]
            guard FileManager.default.temporaryDirectory.path.hasPrefix(folder) else { return Kotlin.log("file case: FAILED the cases are not in \(folder)", error: true) }
            for (name, run) in all where only == nil || only == name { await report(name, run) }
            let after = Result { try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0 != ".indium" }.sorted() }
            if case (.success(let one), .success(let two)) = (before, after), one == two { Kotlin.log("file case: ok \(two.count) there as before") } else { Kotlin.log("file case: FAILED there before: \(before), now: \(after)", error: true) }
            Kotlin.log("file case: end")
        }
    }

    private func report(_ name: String, _ run: () async throws -> Void) async {
        let start = Date()
        var wrong: Error?
        do { try await run() } catch { wrong = error }
        let time = Int(Date().timeIntervalSince(start) * 1000)
        // Android 10 writes a line for each file it opened, and its log loses what comes right after hundreds of them.
        try? await Task.sleep(for: .milliseconds(500))
        if let wrong { Kotlin.log("file case: FAILED \(name): \(wrong)", error: true) } else { Kotlin.log("file case: ok \(name) (\(time) ms)") }
    }

    private func compareCalls(in folder: String) async throws {
        let plain = model.coordinator.layout!.downloadsRoot.path + "/.indium-test", picked = folder + "/.indium-test"
        let (one, two) = try await Task.detached {
            func lines(_ place: String) throws -> [String] {
                // A run that was ended leaves it.
                try? FileManager.default.removeItem(atPath: place)
                try FileManager.default.createDirectory(atPath: place, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(atPath: place) }
                // Which names can be is another matter, "." and ".." are left out of the plain one, and the system has no flock() where the
                // user's folders are.
                return String(cString: indium_files_test(place)).split(separator: "\n").map(String.init).filter { line in !["name ", "  there", "fdopendir:", "list:", "seekdir", "left:", "flock:", "symlink:", "link:"].contains { line.hasPrefix($0) } }
            }
            return (try lines(plain), try lines(picked))
        }.value
        guard two.contains("append, said later: onetwothreefour") else { throw CaseFailure("what is added to a file goes over its beginning") }
        let other = zip(one, two).filter { $0 != $1 }.map { "\($0) / \($1)" }
        // (One line for each: the system leaves out what is too long.)
        if !other.isEmpty { try? await Task.sleep(for: .milliseconds(500)) }
        for line in other.prefix(20) { Kotlin.log("file case: differs: \(line.prefix(300))", error: true) }
        guard one.count > 100, one.count == two.count, other.isEmpty else { throw CaseFailure("\(one.count) and \(two.count) lines, \(other.count) differ") }
    }
}

/// Gives the folders a program asks for.
@MainActor private final class Giver: ProgramPrompter {
    let gives: (ProgramQuestion) -> JSONValue?
    init(_ gives: @escaping (ProgramQuestion) -> JSONValue?) { self.gives = gives }
    func show(_ question: ProgramQuestion) { question.answer(gives(question)) }
    func hide(_ question: ProgramQuestion) {}
    func remind(_ question: ProgramQuestion) {}
}

extension Bridge {
    /// Its task saves in the folder, and it is given two folders in there.
    private func runProbe(_ source: URL, in folder: URL) async throws {
        let files = FileManager.default, user = folder.appendingPathComponent("User"), work = user.appendingPathComponent("Work"), look = user.appendingPathComponent("Look")
        let coordinator = model.coordinator, desk = model.pluginService.desk, old = desk.prompter
        guard let folders = desk.folders, let layout = coordinator.layout else { throw CaseFailure("no folders") }
        let giver = Giver { question in
            let writes = question.prompt.writes == true
            return (try? folders.add(question.prompt.id == "work" ? work : look, plugin: question.prompt.plugin, task: question.task, question: question.prompt.id, writing: writes)).map { .string($0.id) }
        }
        try? files.removeItem(at: user)
        try files.createDirectory(at: work.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try files.createDirectory(at: look, withIntermediateDirectories: true)
        for (file, text) in [("Work/a.txt", "hello"), ("Work/sub/b.txt", "deep"), ("Look/r.txt", "look")] { try Data(text.utf8).write(to: user.appendingPathComponent(file)) }
        let place = try layout.places.add(folder)
        let plugin = try model.plugins.install(from: source, namespace: "local")
        desk.prompter = giver
        var made: [UUID] = []
        defer {
            desk.prompter = old
            made.forEach { coordinator.delete($0, deleteFiles: true) }
            folders.all(of: plugin.id).forEach { folders.takeBack($0.id) }
            try? model.plugins.uninstall(plugin.id)
            try? files.removeItem(at: user)
        }
        guard let engine = plugin.engineRef else { throw CaseFailure("it has no engine") }
        func result(_ scenario: String) async throws -> JSONValue? {
            let request = TaskRequest(url: URL(string: "probe://\(scenario)/x")!)
            var task = DownloadTask(title: "Probe \(scenario)", kind: .unknown, engine: engine, entries: [TaskEntry(name: "x", request: request)],
                                    descriptor: TaskDescriptor(engine: engine.id, requests: [.request(request)]))
            task.outside = place.id
            coordinator.add(task)
            made.append(task.id)
            // (A container's image may have to come first.)
            for _ in 0..<1200 {
                if let now = model.store.task(task.id), now.state == .completed || now.state == .failed {
                    guard now.state == .completed else { throw CaseFailure("\(scenario): \(now.entries.first?.error ?? "failed")") }
                    return now.engineState
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw CaseFailure("\(scenario) does not end")
        }
        func same(_ is: JSONValue?, _ wanted: String) throws {
            guard try `is` == JSONDecoder().decode(JSONValue.self, from: Data(wanted.utf8)) else { throw CaseFailure("\(`is`.map { "\($0)" } ?? "nothing")") }
        }
        try same(try await result("folder"), #"{ "text": "hello there", "size": 11, "old": false, "outside": true }"#)
        let shown = folders.name(try folders.add(work, plugin: plugin.id, task: nil, question: "name", writing: false))
        try same(try await result("handles"), #"""
        {
          "about": ["folder", "\#(shown)", true, false], "same": true, "mode": "direct", "list": [["a.txt", false, 5], ["sub", true, null]], "part": "ee", "written": "onetwo",
          "errors": ["NotFoundError", "TypeError", "NotFoundError", "InvalidModificationError", null, "NotAllowedError", "NotAllowedError"],
          "mounted": { "read": "onetwo", "moved": true, "back": "from inside", "missing": true, "look": "look", "write": true, "remove": true },
          "leaks": false, "gone": true, "still": "from inside"
        }
        """#)
        let left = try files.subpathsOfDirectory(atPath: user.path).sorted()
        guard left == ["Look", "Look/r.txt", "Work", "Work/native.txt", "Work/new", "Work/new/c.txt", "Work/sub", "Work/sub/a.txt", "Work/sub/b.txt"] else { throw CaseFailure("left: \(left)") }
    }
}

private func useFoundation(in folder: String) throws {
    let files = FileManager.default, top = URL(fileURLWithPath: folder).appendingPathComponent("Foundation"), own = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { for place in [top, own] { try? files.removeItem(at: place) } }
    func same(_ a: some Equatable, _ b: some Equatable, _ what: String) throws { guard "\(a)" == "\(b)" else { throw CaseFailure("\(what): \(a), not \(b)") } }
    try files.createDirectory(at: top.appendingPathComponent("a/b"), withIntermediateDirectories: true)
    let file = top.appendingPathComponent("a/one.txt"), text = Data("one".utf8)
    try text.write(to: file)
    try Data("two".utf8).write(to: file, options: .atomic)
    try same(String(decoding: Data(contentsOf: file), as: UTF8.self), "two", "written whole")
    let handle = try FileHandle(forUpdating: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(count: 100_000))
    try handle.close()
    try same(files.attributesOfItem(atPath: file.path)[.size] as? Int ?? -1, 100_003, "size")
    try files.copyItem(at: top.appendingPathComponent("a"), to: top.appendingPathComponent("copy"))
    try files.moveItem(at: top.appendingPathComponent("copy/one.txt"), to: top.appendingPathComponent("a/b/moved.txt"))
    try same(files.subpathsOfDirectory(atPath: top.path).sorted().joined(separator: " "), "a a/b a/b/moved.txt a/one.txt copy copy/b", "the tree")
    // From the app's own folder, and back.
    try files.createDirectory(at: own.appendingPathComponent("in"), withIntermediateDirectories: true)
    try text.write(to: own.appendingPathComponent("in/x.txt"))
    try files.moveItem(at: own.appendingPathComponent("in"), to: top.appendingPathComponent("in"))
    try same(files.fileExists(atPath: own.appendingPathComponent("in").path), false, "moved from the app's own")
    try files.moveItem(at: top.appendingPathComponent("in/x.txt"), to: own.appendingPathComponent("y.txt"))
    try same(String(decoding: Data(contentsOf: own.appendingPathComponent("y.txt")), as: UTF8.self), "one", "moved to the app's own")
    _ = try files.replaceItemAt(file, withItemAt: top.appendingPathComponent("a/b/moved.txt"))
    try same(files.contentsOfDirectory(atPath: top.appendingPathComponent("a/b").path).count, 0, "replaced")
    try files.removeItem(at: top)
    try same(files.fileExists(atPath: top.path), false, "removed")
}
#endif
