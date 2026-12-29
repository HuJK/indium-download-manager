import DMCore
import XCTest
@testable import Indium

/// An engine that a plug-in brings can be all that a built-in one is: a stand-in for a torrent client on a server, which declares what
/// the app's own does, says the same, and then has the files brought here.
@MainActor
final class InterfaceTests: XCTestCase {
    private var model: AppModel { .shared }

    private static let engine = """
    let task = null;
    const info = (state) => ({ state, peers: 'Peers: 3 (seeds: 2)', uploaded: 5000, ratio: 0.5, magnet: 'magnet:?xt=urn:btih:0123' });
    const rest = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
    const bring = (names) => indium.create({ files: names.map((name) => ({ name, request: { url: `${indium.settings.server}file.bin?${name}` } })) });
    indium.engine.onAdd(async () => ({ name: 'Remote', files: ['file.bin', 'other.bin'].map((name) => ({ name, size: 300000 })) }));
    indium.engine.onStart(async (start) => {
      task = start;
      if (start.idle) return;
      let names = start.files.map((file) => file.name);
      if (start.again.length > 0) { bring(start.again); return; }
      if (start.children.length > 0) return;
      indium.stages([{ id: 'remote', title: 'Downloading Elsewhere', weight: 60 }, { id: 'back', title: 'Copying Back', weight: 40 }]);
      indium.state('elsewhere');
      (async () => {
        for (let part = 0; part <= 1; part += 0.25) {
          indium.progress({ stage: 'remote', fraction: part, rate: 1000, uploadRate: 500, info: info('Downloading') });
          await rest(400);
        }
        indium.state('running');
        indium.progress({ stage: 'back', received: 0, expected: 600000 });
        await bring(names);
      })();
    });
    indium.engine.onChild(({ type, child }) => {
      if (type === 'failed') return indium.state({ failed: child.error });
      indium.progress({ stage: 'back', received: child.received, expected: child.expected, info: info('Seeding') });
      if (type !== 'finished') return;
      indium.files(child.files);
      indium.state(task.descriptor.options.seeding === 'off' ? 'completed' : 'seeding');
    });
    indium.engine.onUpdate((change) => {
      if (change.again) return bring(change.again);
      if (change.options && change.options.seeding) indium.state(change.options.seeding === 'off' ? 'completed' : 'seeding');
    });
    indium.engine.onStop((stop) => { if (stop.reason === 'cancel') indium.storage.set('gone', String(stop.deleteFiles)); });
    """

    func testARemoteTorrentClientIsNoLess() async throws {
        try Stage.requireOwnHome()
        try await Stage.until("the main window") { Stage.main != nil }
        // What the built-in one declares, word for word.
        let own = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../App/BuiltinPlugins/libtorrent").standardizedFileURL
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: own.appendingPathComponent("plugin.json"))) as? [String: Any])
        let site = try XCTUnwrap(ProcessInfo.processInfo.environment["INDIUM_SITE"])
        manifest["id"] = "remote-torrents"
        manifest["name"] = "Remote Torrents"
        manifest["settings"] = [["name": "server", "title": "Server", "type": "string", "value": site]]
        manifest["engine"] = ["entry": "engine.js", "accepts": ["schemes": ["remote-magnet"]], "parameters": ["url", ["file": ["torrent"]]], "handles": ["remove", "leaveOut", "rename", "again"],
                              "permissions": ["network": ["*"], "storage": true]] as [String: Any]
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: manifest).write(to: source.appendingPathComponent("plugin.json"))
        try FileManager.default.copyItem(at: own.appendingPathComponent("locales"), to: source.appendingPathComponent("locales"))
        try Data(Self.engine.utf8).write(to: source.appendingPathComponent("engine.js"))
        let plugin = try model.plugins.install(from: source, namespace: "local")
        defer { model.uninstall(plugin) }
        try await Stage.until("its engine") { self.model.coordinator.registeredEngineIDs.contains(plugin.id) }
        let remote = EngineRef(id: plugin.id, displayName: "Remote Torrents", backgroundCapable: false), builtin = try XCTUnwrap(model.plugins.plugin("builtin/libtorrent")).id
        let ownRef = EngineRef(id: builtin, displayName: "libtorrent", backgroundCapable: false)
        for place in [PluginFieldPlace.taskOptions, .taskInfo] {
            XCTAssertFalse(model.fields(place, of: ownRef).isEmpty)
            XCTAssertEqual(model.fields(place, of: remote), model.fields(place, of: ownRef))
        }

        // A task on it: it works elsewhere first, and then the files come here.
        let form = NewTaskForm(NewTaskRequest(subject: .links("remote-magnet:?xt=urn:btih:0123")), model: model)
        form.begin()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Remote \(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        form.spot = try SaveSpot(folder, in: model.layout)
        try await Stage.until("its files") { form.canMake && form.lead?.id == plugin.id && form.lines.first?.files?.count == 2 }
        let isMade = await form.make { true }
        XCTAssertTrue(isMade)
        let id = try XCTUnwrap(model.store.tasks.first?.id)
        func task() -> DownloadTask { model.store.task(id)! }
        try await Stage.until("half of the first part") { task().stage?.id == "remote" && task().fractionCompleted == 0.5 }
        (Stage.shell.picked, Stage.shell.showsDetails) = ([id], true)
        XCTAssertEqual(model.stateText(of: task()), "Downloading Elsewhere")
        XCTAssertEqual(try XCTUnwrap(task().overallFraction), 0.3, accuracy: 0.001)
        XCTAssertEqual(model.amountText(of: task()), AppModel.percent(0.5))
        XCTAssertEqual(task().goesOnElsewhere, true)

        // The same words as for a torrent that is as far.
        var twin = DownloadTask(title: "Twin", kind: .folder, engine: ownRef, entries: task().entries)
        (twin.stages, twin.stageProgress) = (task().stages, task().stageProgress)
        model.store.add(twin)
        model.store.setLiveProgress(twin.id, model.store.liveProgress[id])
        XCTAssertEqual(model.facts(of: twin).map { "\($0.title): \($0.value)" }, model.facts(of: task()).map { "\($0.title): \($0.value)" })
        XCTAssertEqual(model.facts(of: twin).map(\.title), ["Upload Speed", "libtorrent", "Connections", "Uploaded", "Share Ratio"])
        XCTAssertEqual(model.links(of: twin).map(\.link), ["magnet:?xt=urn:btih:0123"])
        XCTAssertEqual([model.links(of: task()).map(\.title), [model.stateText(of: task())], [model.amountText(of: task())]], [model.links(of: twin).map(\.title), [model.stateText(of: twin)], [model.amountText(of: twin)]])
        XCTAssertEqual(model.options(of: twin).map(\.field.name), model.options(of: task()).map(\.field.name))
        XCTAssertEqual(model.coordinator.engine(for: remote)?.handles.isSuperset(of: model.coordinator.engine(for: ownRef)?.handles ?? []), true)
        model.store.remove(twin.id)
        try await Stage.shoot(Stage.main, "stages")

        try await Stage.until("it seeds", 30) { task().state == .seeding || task().state == .failed }
        XCTAssertEqual(task().state, .seeding, task().trouble ?? "")
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".bin") }.count, 2)

        try await Stage.shoot(Stage.main, "seeding")
        // The button beside the bar.
        let window = try XCTUnwrap(Stage.main)
        Stage.click(CGPoint(x: window.frame.width - 24, y: window.frame.height - 74), in: window)
        try await Stage.until("its fields") { window.attachedSheet != nil }
        try await Stage.rest(1)
        try await Stage.shoot(window.attachedSheet, "options")
        let sheet = try XCTUnwrap(window.attachedSheet), words = try await Stage.texts(in: sheet).map(\.text)
        XCTAssertTrue(["Task Options", "When done", "Follow settings"].allSatisfy { word in words.contains { $0.contains(word) } }, "\(words)")
        try await Stage.click("Done", in: sheet)
        try await Stage.until("they are closed") { window.attachedSheet == nil }
        XCTAssertNotNil(model.place(of: try XCTUnwrap(model.files(of: id)?.items(in: "").first), in: id), "what seeds can be opened")

        // One file once more, which only its engine can.
        let file = try XCTUnwrap(model.files(of: id)?.items(in: "").first { $0.name == "file.bin" })
        XCTAssertTrue(model.canFetchAgain(file, in: id))
        model.fetchAgain(file, in: id)
        try await Stage.until("it is gone") { try! FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".bin") }.count == 1 }
        try await Stage.until("it is here again", 20) { task().state == .seeding && (try! FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".bin") }.count) == 2 }

        // No more seeding, and then after all: its program is started for that.
        let seeding = try XCTUnwrap(model.options(of: task()).first { $0.field.name == "seeding" }).field
        model.coordinator.stopSeeding(id)
        XCTAssertEqual(task().state, .completed)
        XCTAssertEqual(model.options(of: task()).map(\.field.name), ["seeding"])
        XCTAssertEqual(model.links(of: task()).map(\.link), ["magnet:?xt=urn:btih:0123"])
        try await Task.sleep(for: .seconds(0.5))
        model.use(seeding, .string("on"), of: id)
        try await Stage.until("it seeds again") { task().state == .seeding }
        model.use(seeding, .string("off"), of: id)
        try await Stage.until("and stops") { task().state == .completed }

        // It goes, and what is elsewhere with it, though nothing of it runs.
        try await Task.sleep(for: .seconds(0.5))
        model.delete(id, deleteFiles: true)
        try await Stage.until("it was told") { self.model.plugins.storage(for: plugin.id).get("gone") == "true" }
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".bin") }, [])
    }
}
