import XCTest
@testable import DMCore

/// The parameters of a create-task request that cannot be written down.
@MainActor
final class TaskHandleTests: XCTestCase {
    private final class Handle: TaskHandle {
        nonisolated let kind: TaskHandleKind, engine = EngineRef.webMSE
        let request = TaskRequest(url: URL(string: "https://a.test/watch")!)
        func stringify() -> String { "a page" }
        var gone: String?
        private(set) var taken = 0, released = 0
        init(_ kind: TaskHandleKind = .mediaSource) { self.kind = kind }
        func take() { taken += 1 }
        func release() { if taken == 0 { released += 1 } }
    }

    private final class Engine: DownloadEngine {
        nonisolated let ref: EngineRef
        let store: TaskStore, takes: Bool
        private(set) var starts: [EngineStart] = []
        init(_ ref: EngineRef, _ store: TaskStore, takes: Bool = true) { self.ref = ref; self.store = store; self.takes = takes }
        func start(_ message: EngineStart) {
            starts.append(message)
            if takes { for case let handle as Handle in [message.handle].compactMap({ $0 }) + message.handles.values { handle.take() } }
            store.update(message.taskID) { $0.entries[0].state = .downloading }
        }
        func start(_ taskID: UUID) {}
        func pause(_ taskID: UUID) { store.update(taskID) { $0.entries[0].state = .paused } }
        func cancel(_ taskID: UUID, deleteFiles: Bool) { store.remove(taskID) }
    }

    private var store: TaskStore!
    private var coordinator: TaskCoordinator!

    override func setUp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("handles-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let layout = StorageLayout(downloadsRoot: dir.appendingPathComponent("d"), supportRoot: dir.appendingPathComponent("s"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout, maxConcurrent: 1)
    }

    private func task(_ engine: EngineRef, _ name: String = "a.mp4") -> DownloadTask {
        let request = TaskRequest(url: URL(string: "https://a.test/watch")!)
        return DownloadTask(title: name, kind: engine.taskKind, engine: engine, entries: [TaskEntry(name: name, request: request)])
    }

    func testTheEngineGetsItOnceAndAtOnce() {
        let engine = Engine(.webMSE, store)
        coordinator.register(engine)
        coordinator.register(Engine(.http, store))
        coordinator.add(task(.http)) // takes the only slot
        let handle = Handle(), made = task(.webMSE)
        coordinator.add(made, handle: handle)
        XCTAssertTrue(engine.starts.first?.handle === handle, "a page does not wait for a slot")
        XCTAssertEqual([handle.taken, handle.released], [1, 0])
        coordinator.pause(made.id)
        coordinator.maxConcurrent = 0
        coordinator.resume(made.id)
        XCTAssertEqual(engine.starts.count, 2)
        XCTAssertNil(engine.starts[1].handle)
    }

    /// Files a plug-in's extension made: those the user ticked go to the engine, the others go back.
    func testFilesHaveHandlesOfTheirOwn() throws {
        let engine = Engine(.gopeed, store), handles = (0..<3).map { _ in Handle() }
        coordinator.register(engine)
        let request = TaskRequest(url: URL(string: "https://a.test/watch")!)
        var answer = EngineAnswer(files: ["a", "b", "c", "d"].map { ResolvedFile(name: $0, request: request) })
        answer.handles = [0: handles[0], 2: handles[1], 3: handles[2]]
        let plan = EnginePlan(.gopeed, EngineOffer(request), answer), new = try NewTask([(plan, [0, 1, 3])], source: TaskSource())
        try coordinator.add(new)
        plan.release()
        XCTAssertEqual(handles.map(\.taken), [1, 0, 1])
        XCTAssertEqual(handles.map(\.released), [0, 1, 0])
        XCTAssertEqual(Set(engine.starts[0].handles.keys), [new.task.entries[0].id, new.task.entries[2].id])
        coordinator.pause(new.task.id)
        coordinator.resume(new.task.id)
        XCTAssertTrue(engine.starts[1].handles.isEmpty)
        // It is gone before the user presses the button.
        handles[0].gone = "The page was closed"
        XCTAssertThrowsError(try NewTask([(plan, [0])], source: TaskSource())) { XCTAssertEqual($0.localizedDescription, "The page was closed") }
        XCTAssertNoThrow(try NewTask([(plan, [1])], source: TaskSource()))
    }

    func testWhatNobodyTakesGoesBack() {
        coordinator.register(Engine(.http, store, takes: false))
        let handle = Handle()
        coordinator.add(task(.http), handle: handle)
        XCTAssertEqual(handle.released, 1)
        // A plugin's engine that is gone.
        let orphan = Handle()
        coordinator.add(task(EngineRef(id: "x/gone", displayName: "Gone", backgroundCapable: false)), handle: orphan)
        XCTAssertEqual(orphan.released, 1)
    }

    /// "an engine that requires a parameter nobody can type cannot be made by hand".
    func testAnEngineThatNeedsOneCannotBeCreatedByHand() throws {
        coordinator.register(Engine(.webMSE, store))
        coordinator.register(Engine(.http, store))
        let link = [TaskRequest(url: URL(string: "https://a.test/watch")!)]
        XCTAssertEqual(coordinator.selector.candidates(for: link).map(\.ref), [.http, .libcurl])
        XCTAssertThrowsError(try coordinator.select(.named(EngineRef.webMSE.id), for: link)) {
            XCTAssertEqual($0 as? EngineSelectionError, .needsHandle("MSE Recording"))
        }
        XCTAssertThrowsError(try coordinator.select(.named(EngineRef.webMSE.id), for: link, handle: .pageDownload))
        XCTAssertEqual(try coordinator.select(.named(EngineRef.webMSE.id), for: link, handle: .mediaSource), .chosen(.webMSE))
        XCTAssertEqual(try coordinator.select(.auto, for: link, handle: .mediaSource), .chosen(.http), "never picked by itself")
    }

    /// Only what the user changed is the user's: the engine may name the rest (a page's title that came late).
    func testAFilledInNameIsNotTheUsers() throws {
        coordinator.register(Engine(.webMSE, store))
        let defaults = TaskNames(title: "YouTube", file: "YouTube.mp4")
        func add(_ placement: TaskPlacement) throws -> UUID {
            var made = task(.webMSE)
            made.place(placement)
            coordinator.add(made, handle: Handle())
            _ = coordinator.engine(made.id, fileName: "Episode 3.mp4")
            return made.id
        }
        let left = try XCTUnwrap(store.task(add(TaskPlacement(directory: "Films", defaults: defaults))))
        XCTAssertEqual([left.title, left.finalName, left.directory], ["YouTube", "Episode 3.mp4", "Films"], "the title is no file's name")
        XCTAssertEqual(left.entries[0].name, "YouTube.mp4")
        let untitled = try XCTUnwrap(store.task(add(TaskPlacement(defaults: TaskNames(file: "YouTube.mp4")))))
        XCTAssertEqual(untitled.title, "Episode 3.mp4")
        let changed = try XCTUnwrap(store.task(add(TaskPlacement(title: "Mine", name: "mine", defaults: defaults))))
        XCTAssertEqual([changed.title, changed.finalName], ["Mine", "mine"])
        // Only the file's name changed: the task keeps the request's title.
        let file = try XCTUnwrap(store.task(add(TaskPlacement(name: "mine.mp4", defaults: defaults))))
        XCTAssertEqual([file.title, file.finalName], ["YouTube", "mine.mp4"])
    }
}
