import DMCore
import Foundation
import Observation

/// One recording: the page that moved into the task, still the same web view, whose player gets media
/// sources of ours (`MediaSourceScript.js`) and so loads the video without showing it.
@MainActor
@Observable
final class RecordingSession {
    let taskID: UUID
    let recorder: MediaSourceRecorder
    let page: any RecordablePage
    /// How much of the video is here, and how long it is (0: unknown), in seconds.
    private(set) var recorded = 0.0
    private(set) var duration = 0.0
    private(set) var isPlaying = false
    /// The page did not bring these parts, however often it was asked: the user tries again, or saves it without them.
    private(set) var missing: [Range<Double>] = []
    /// The media source the page's player is on.
    @ObservationIgnored private(set) var source: String?
    @ObservationIgnored private weak var engine: RecordingEngine?
    @ObservationIgnored private var lastReport = Date.distantPast
    @ObservationIgnored private var ending: Task<Void, Never>?
    /// So long after a video the page may begin the next one (s).
    private let next: Double
    @ObservationIgnored private var titles: RecordingTitles

    init(taskID: UUID, recorder: MediaSourceRecorder, page: any RecordablePage, engine: RecordingEngine, next: Double) {
        self.next = next
        self.taskID = taskID
        self.recorder = recorder
        self.page = page
        self.engine = engine
        titles = RecordingTitles(page: page.pageURL, title: page.title)
        page.titled[ObjectIdentifier(self)] = { [weak self] in self?.titled($0) }
    }

    /// By media source: the names of the videos that are not the one the task is called after.
    var otherTitles: [String: String] { titles.others }

    private func titled(_ title: String) {
        if let title = titles.page(is: title, at: page.pageURL) { engine?.titled(taskID, title) }
    }

    /// What the page's player says; `source`: which of its media sources it plays.
    func player(_ source: String, has recorded: Double, of duration: Double, playing: Bool, event: String) {
        if let title = titles.plays(source, length: max(recorded, duration), ended: event == "ended", at: page.pageURL) {
            engine?.titled(taskID, title)
        }
        self.source = source
        self.recorded = recorded
        self.duration = duration
        if playing != isPlaying {
            isPlaying = playing
            engine?.playingChanged(self)
        }
        if playing {
            ending?.cancel()
            ending = nil
            if !missing.isEmpty { missing = [] }
        }
        if event == "ended" { ended() } else if event == "enough" { ended(waiting: false) } else if event == "missing" { lacks() }
    }

    /// Whether something did not come. Of an ad the page has left behind, nobody can ask for it again.
    @discardableResult private func lacks() -> Bool {
        missing = recorder.sources.values.filter { !$0.isGone || $0.film?.span.upperBound ?? 0 >= 60 }.sorted { $0.number < $1.number }.flatMap(\.missing)
        if !missing.isEmpty { engine?.lacks(self) }
        return !missing.isEmpty
    }

    func again() {
        // The page has left them all behind.
        guard recorder.sources.values.contains(where: { !$0.missing.isEmpty && !$0.isGone }) else { return _ = lacks() }
        missing = []
        recorder.again()
    }

    /// Played to the end: the recording is done, unless the page goes on (an ad before the video).
    private func ended(waiting: Bool = true) {
        ending?.cancel()
        ending = Task { [weak self] in
            var waited = 0.0
            while waiting {
                guard let self, !Task.isCancelled else { return }
                // Something else is loaded but not playing yet: it gets a minute.
                if waited >= next, next == 0 || !recorder.hasMore || waited >= max(60, next) { break }
                try? await Task.sleep(for: .seconds(0.5))
                waited += 0.5
            }
            guard let self, !Task.isCancelled, !lacks() else { return }
            engine?.finish(taskID)
        }
    }

    func progressed() {
        guard Date().timeIntervalSince(lastReport) > 0.5 else { return }
        lastReport = Date()
        engine?.progressed(self)
    }

    func locked() { failed(L("This video is protected by DRM; a recording of it can't be played")) }
    func failed(_ reason: String) { engine?.failed(taskID, reason) }

    /// The page's web view, kept in the window behind everything while nobody looks at it: out of the
    /// window WebKit slows its page down.
    func park() { page.web?.hide(size: nil) }

    fileprivate func end() {
        page.titled[ObjectIdentifier(self)] = nil
        ending?.cancel()
        recorder.pause()
        page.taskEnded()
    }
}

/// A web page that an engine works with, for the user to look at.
struct EnginePage: Identifiable {
    let id = UUID()
    let title: String
    let page: any RecordablePage
    /// Said when it opens, with its heading.
    let about: String, note: String
    /// The user has closed it.
    let gone: @MainActor () -> Void
}

/// `builtin/webmse`: MSE recording. A task holds the page itself; what its player loads goes into an MP4 as it comes
/// (`RecordedFile`), one per media source: an ad and the video after it are two files of the task, and play while they
/// grow. The page cannot be opened again where it was, so after the app was ended only what is there can still be saved.
///
/// Nothing plays, so WebKit has nothing to pause behind other apps; the app itself needs iOS 26's permit to go
/// on there (`BackgroundPermitProvider`). Without one the task waits until the app is in front again.
@MainActor
final class RecordingEngine: ForegroundOnlyEngine {
    nonisolated let ref = EngineRef.webMSE
    private let store: TaskStore
    private let layout: StorageLayout
    private weak var coordinator: TaskCoordinator?
    /// Shows the user the page of a recording.
    var show: ((EnginePage) -> Void)?
    private var sessions: [UUID: RecordingSession] = [:]
    private var saving: [UUID: Task<Void, Never>] = [:]
    /// The films of the files that are not in their place yet.
    private var films: [UUID: RecordedFile] = [:]

    init(store: TaskStore, layout: StorageLayout, coordinator: TaskCoordinator) {
        self.store = store
        self.layout = layout
        self.coordinator = coordinator
        let own = Set(store.allTasks.filter { $0.engine.id == ref.id }.compactMap { Self.folderName($0) })
        for left in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where !own.contains(left) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(left))
        }
        for task in store.allTasks where task.engine.id == ref.id && task.state != .completed && task.state != .failed {
            pageGone(task.id)
        }
    }

    /// Recordings lie together, outside the tasks' own folders: they begin before there is a task.
    var root: URL { layout.stagingDir.appendingPathComponent("recordings", isDirectory: true) }

    func session(_ taskID: UUID) -> RecordingSession? { sessions[taskID] }

    // MARK: The task's own fields (`EngineDeclaration.webMSE`)

    /// What the buttons are for now: the page while there is one, and saving as long as there is something to save.
    private func tellFields(_ taskID: UUID) {
        let session = sessions[taskID], saves = saving[taskID] == nil && (session != nil || hasLeft(taskID))
        let title = session == nil ? L("Save What Was Received as Video") : session?.missing.isEmpty == false ? L("Save Anyway") : L("Stop Here and Save as Video")
        coordinator?.engine(taskID, fields: ["page": FieldChange(state: FieldState(shown: session != nil)), "finish": FieldChange(state: FieldState(shown: saves, title: title))])
    }

    func update(_ taskID: UUID, _ message: EngineUpdate) {
        guard case .action(let name) = message else { return }
        if name == "finish" { return finish(taskID) }
        guard name == "page", let session = sessions[taskID] else { return }
        show?(EnginePage(title: store.task(taskID)?.title ?? "", page: session.page, about: L("For Debugging"),
                         note: L("This is the player the engine downloads the video with. You can close this screen at any time; the download goes on.\n\nTake care that the web page inside does not change to another one, for example through a link or its previous page: the player would be gone and the download broken.\n\nIf the video has stopped and does not go on by itself, press Play here and the download goes on. Please also report what happened."),
                         gone: { [weak session] in session?.park() }))
    }

    /// How far it is: seconds are what counts here.
    private func info(_ session: RecordingSession) -> [String: JSONValue] {
        let recorded = RecordingRange.time(session.recorded)
        return ["recorded": .string(session.duration > 0 ? "\(recorded) / \(RecordingRange.time(session.duration))" : recorded),
                "missing": .string(session.missing.map(Self.time).joined(separator: ", "))]
    }

    /// The page is gone, what it brought is still here.
    func hasLeft(_ taskID: UUID) -> Bool {
        guard let task = store.task(taskID), task.state != .completed, sessions[taskID] == nil, let folder = folder(task) else { return false }
        return FileManager.default.fileExists(atPath: folder.path)
    }

    // MARK: The page becomes a task

    /// The user agreed: the page moves into the task.
    func start(_ message: EngineStart) {
        guard let handle = message.handle as? MediaSourceHandle else { return start(message.taskID) }
        guard let (recorder, page) = handle.take() else { return set(message.taskID, .failed, L("The page is gone; recording didn't start")) }
        store.update(message.taskID) { $0.engineState = Self.state(folder: recorder.folder.lastPathComponent, films: [:]) }
        set(message.taskID, .downloading)
        let session = RecordingSession(taskID: message.taskID, recorder: recorder, page: page, engine: self, next: RecordingRange(message.descriptor.options).next)
        sessions[message.taskID] = session
        page.handOver()
        session.park()
        page.web?.runsUnseen()
        page.web?.swipesBack(false) // from the edge it would take the video away
        coordinator?.engine(message.taskID, stages: [TaskStage(id: "record", title: L("Recording"), weight: 95), TaskStage(id: "save", title: L("Saving as video..."), weight: 5)])
        tellFields(message.taskID)
        recorder.accept(session, RecordingRange(message.descriptor.options))
    }

    /// Names the user did not choose follow the page's.
    func titled(_ taskID: UUID, _ title: String) {
        _ = coordinator?.engine(taskID, fileName: MediaSourceHandle.file(title))
        store.update(taskID) { if $0.titleChosen != true { $0.title = title } }
        if let session = sessions[taskID] { list(session) }
    }

    func progressed(_ session: RecordingSession) {
        list(session)
        guard let task = store.task(session.taskID) else { return }
        let part = session.duration > 0 ? session.recorded / session.duration : 0
        for (id, source) in session.recorder.sources where !source.isDone {
            guard let entry = task.entries.first(where: { films[$0.id] === source.file }) else { continue }
            let bytes = source.file.contents.bytes
            // How long it becomes is a guess; a live stream has no size, also when an ad before it had one.
            let expected = id != session.source ? bytes : part > 0.02 ? max(bytes, Int64(Double(bytes) / min(1, part))) : nil
            store.updateEntry(task: task.id, entry: entry.id) { ($0.receivedBytes, $0.expectedBytes, $0.isEstimate) = (bytes, expected, true) }
            // The page has gone on to another one: this film is over.
            if source.ended, session.recorder.sources.values.contains(where: { $0.number != source.number && !$0.ended && $0.bytes > 0 }) { finish(source.file, id, entry.id, session) }
        }
        guard let now = store.task(session.taskID) else { return }
        coordinator?.engine(session.taskID, progress: EngineProgress(stage: "record", receivedBytes: now.receivedBytes, expectedBytes: now.expectedBytes, isEstimate: now.entries.contains { $0.isEstimate == true }, info: info(session)))
    }

    /// Every media source is a file of the task, once there is a second of it: the first one takes the place the task began with.
    private func list(_ session: RecordingSession) {
        guard let task = store.task(session.taskID), let first = task.entries.first else { return }
        let sources = session.recorder.sources.values.sorted { $0.number < $1.number }
        for source in sources where source.file.contents.seconds >= 1 && !films.values.contains(where: { $0 === source.file }) {
            if films[first.id] == nil { films[first.id] = source.file } else {
                var entry = TaskEntry(name: "", path: first.path, request: first.request)
                entry.state = first.state
                films[entry.id] = source.file
                store.update(task.id) { $0.entries.append(entry) }
            }
        }
        let own = store.task(task.id)?.entries.compactMap { entry in films[entry.id].map { (entry.id, $0.url.lastPathComponent) } } ?? []
        var titles: [UUID: String] = [:]
        for (source, title) in session.otherTitles {
            guard let file = session.recorder.sources[source]?.file, let entry = films.first(where: { $0.value === file })?.key else { continue }
            titles[entry] = title
        }
        let state = Self.state(folder: session.recorder.folder.lastPathComponent, films: Dictionary(uniqueKeysWithValues: own), titles: titles)
        if store.task(task.id)?.engineState != state { store.update(task.id) { $0.engineState = state } }
        name(task.id)
    }

    /// The longest film is the video and has the task's name; an ad before it is numbered, other videos have their own.
    private func name(_ taskID: UUID) {
        guard let task = store.task(taskID) else { return }
        let base = FileNames.stem(task.finalName), known = task.entries.compactMap { entry in films[entry.id].map { (entry.id, $0.contents) } }
        guard !known.isEmpty else { return }
        let longest = known.max { $0.1.seconds < $1.1.seconds }!.0
        let titles = titles(task)
        var number = 1, names: [UUID: String] = [:], used: Set<String> = [base]
        for (id, contents) in known {
            var name = id == longest ? base : titles[id].map { FileNames.stem(MediaSourceHandle.file($0)) } ?? base
            if id != longest, !used.insert(name).inserted {
                number += 1
                name += " (\(number))"
            }
            names[id] = name + (contents.hasVideo ? ".mp4" : ".m4a")
        }
        guard task.entries.contains(where: { names[$0.id] != nil && names[$0.id] != $0.name }) else { return }
        store.update(taskID) { task in
            // Its name is the task's, whatever the files are called.
            if task.chosenName == nil, task.engineName == nil { task.engineName = task.finalName }
            for i in task.entries.indices { if let name = names[task.entries[i].id] { task.entries[i].name = name } }
        }
    }

    /// One of several films is over while the page goes on. All of it is there; it goes to its place with the others, and
    /// until then the task is not done, however many of its files are.
    private func finish(_ file: RecordedFile, _ source: String, _ entryID: UUID, _ session: RecordingSession) {
        session.recorder.done(source)
        Task {
            guard let done = try? await file.finish() else { return }
            store.updateEntry(task: session.taskID, entry: entryID) { ($0.receivedBytes, $0.expectedBytes, $0.isEstimate) = (done.bytes, done.bytes, nil) }
        }
    }

    // MARK: Played on the way

    var playsUnfinished: Bool { true }

    func readable(_ taskID: UUID, _ entryID: UUID, from offset: Int64) -> ReadablePart? {
        guard let film = films[entryID] else { return nil }
        let bytes = film.contents.bytes - offset
        return bytes > 0 ? ReadablePart(file: film.url, bytes: bytes) : nil
    }

    /// The page is sent to what is watched, and comes back for what it left out (`MediaSourceScript.js`).
    func priority(_ taskID: UUID, _ files: [WantedFile]) {
        guard let session = sessions[taskID] else { return }
        for (id, source) in session.recorder.sources {
            let file = files.first { films[$0.entry] === source.file && $0.rank == 1 }
            session.recorder.want(id, file?.times ?? [])
        }
    }

    func film(_ taskID: UUID, _ entryID: UUID) -> FilmTimes? {
        guard let film = films[entryID] else { return nil }
        return sessions[taskID]?.recorder.sources.values.first { $0.file === film }?.film
    }

    func playingChanged(_ session: RecordingSession) {
        guard session.isPlaying, let task = store.task(session.taskID), ![.downloading, .completed, .failed].contains(task.state) else { return }
        set(task.id, .downloading)
    }

    // MARK: Messages

    func start(_ taskID: UUID) {
        guard saving[taskID] == nil else { return }
        guard let session = sessions[taskID] else { return finish(taskID) } // the page is gone: what is there is saved
        set(taskID, .downloading)
        if !session.missing.isEmpty { session.again() }
        session.recorder.play()
        tellFields(taskID)
    }

    func pause(_ taskID: UUID) {
        guard let session = sessions[taskID] else { return }
        session.recorder.pause()
        set(taskID, .paused)
    }

    func cancel(_ taskID: UUID, deleteFiles: Bool) {
        saving.removeValue(forKey: taskID)?.cancel()
        store.task(taskID)?.entries.forEach { films[$0.id] = nil }
        let session = sessions.removeValue(forKey: taskID)
        session?.end()
        let folder = store.task(taskID).flatMap(folder)
        Task {
            await session?.recorder.close()
            if let folder { try? FileManager.default.removeItem(at: folder) }
        }
        if deleteFiles, let task = store.task(taskID) {
            for case let saved? in task.entries.map(\.savedPath) {
                try? FileManager.default.removeItem(at: layout.root(for: task).appendingPathComponent(saved))
            }
            if !task.worksApart, let coordinator { try? FileManager.default.removeItem(at: coordinator.folder(for: task)) }
        }
        store.remove(taskID)
    }

    // MARK: The end

    /// Closes the page and finishes the films. They stay until they are in place, so a failure can be tried again.
    func finish(_ taskID: UUID) {
        guard saving[taskID] == nil, let task = store.task(taskID), let folder = folder(task), task.state != .completed else { return }
        let session = sessions[taskID]
        if let session { list(session) }
        sessions.removeValue(forKey: taskID)?.end()
        set(taskID, .downloading)
        coordinator?.engine(taskID, progress: EngineProgress(stage: "save", receivedBytes: nil))
        defer { tellFields(taskID) }
        saving[taskID] = Task { [weak self] in
            await session?.recorder.close()
            let result = await Task.detached { Result { try Self.finishAll(folder) } }.value
            guard let self, !Task.isCancelled else { return }
            saving[taskID] = nil
            switch result {
            case .success(let made):
                place(made, of: taskID)
                try? FileManager.default.removeItem(at: folder)
            case .failure(let error):
                set(taskID, .failed, error.localizedDescription)
            }
            tellFields(taskID)
        }
    }

    /// The short ones besides the video (a stub) are left out.
    private nonisolated static func finishAll(_ folder: URL) throws -> [(file: URL, contents: RecordedFile.Contents)] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var made: [(file: URL, contents: RecordedFile.Contents)] = [], problem: (any Error)?
        for name in names where name.hasSuffix(".mp4") {
            let file = folder.appendingPathComponent(name)
            do { made.append((file, try RecordedFile.finish(file))) } catch { problem = error }
        }
        if let longest = made.map(\.contents.seconds).max(), longest > 1 { made.removeAll { $0.contents.seconds < 1 } }
        guard !made.isEmpty else { throw problem ?? RecordedFile.Failure.nothing }
        return made
    }

    private func place(_ made: [(file: URL, contents: RecordedFile.Contents)], of taskID: UUID) {
        guard let task = store.task(taskID), let first = task.entries.first, let coordinator else { return }
        let known = films(task)
        // Too short to have been listed while it was recorded, or listed under another name.
        var taken: [UUID: Int] = [:]
        for (i, film) in made.enumerated() { if let id = known.first(where: { $0.value == film.file.lastPathComponent })?.key { taken[id] = i } }
        for i in made.indices where !taken.values.contains(i) {
            if let free = task.entries.first(where: { taken[$0.id] == nil && known[$0.id] == nil }) { taken[free.id] = i } else {
                let entry = TaskEntry(name: "", path: first.path, request: first.request)
                store.update(taskID) { $0.entries.append(entry) }
                taken[entry.id] = i
            }
        }
        for (id, i) in taken { films[id] = RecordedFile(made[i].file, finished: made[i].contents) }
        name(taskID)
        store.update(taskID) { $0.engineState = nil }
        // An ad came along: the files go in a folder of the video's name.
        coordinator.decideKind(taskID, made: Set(taken.keys))
        // The names so far ended in ".mp4" before anyone knew what it would be.
        if taken.count == 1, let entry = store.task(taskID)?.entries.first {
            let name = FileNames.stem(entry.name) + "." + (entry.name as NSString).pathExtension
            store.update(taskID) { if $0.chosenName != nil { $0.chosenName = name } else if $0.engineName != nil { $0.engineName = name } }
        }
        for entry in store.task(taskID)?.entries ?? [] {
            guard let i = taken[entry.id] else { continue }
            store.placeFinishedFile(taskID: taskID, entryID: entry.id, staged: made[i].file, suggestedName: entry.name, layout: layout)
            films[entry.id] = nil
        }
    }

    /// It is not whole. The page stays, for another try.
    func lacks(_ session: RecordingSession) {
        set(session.taskID, .needsUser, L("Missing: \(session.missing.prefix(3).map(Self.time).joined(separator: ", ") + (session.missing.count > 3 ? "..." : ""))"))
        coordinator?.engine(session.taskID, progress: EngineProgress(receivedBytes: store.task(session.taskID)?.receivedBytes, info: info(session)))
        tellFields(session.taskID)
    }

    static func time(_ part: Range<Double>) -> String { RecordingRange.time(part.lowerBound) + "-" + RecordingRange.time(part.upperBound) }

    func failed(_ taskID: UUID, _ reason: String) {
        sessions.removeValue(forKey: taskID)?.end()
        set(taskID, .failed, reason)
        tellFields(taskID)
    }

    /// The page is no more (the app was ended, WebKit's process died): what is there can be saved.
    func pageGone(_ taskID: UUID) {
        sessions.removeValue(forKey: taskID)?.end()
        set(taskID, .needsUser, L("The page is closed, so capturing can't go on"))
        tellFields(taskID)
    }

    /// The page's web process died.
    func pageGone(_ page: any RecordablePage) {
        if let session = sessions.values.first(where: { $0.page === page }) { pageGone(session.taskID) }
    }

    // MARK: Behind other apps

    func enterBackground() {
        for id in sessions.keys where store.task(id)?.state == .downloading {
            set(id, .needsForeground)
        }
    }

    func enterForeground() {
        for id in sessions.keys where store.task(id)?.state == .needsForeground { set(id, .downloading) }
    }

    func needsForeground(_ taskID: UUID) -> Bool { sessions[taskID] != nil || saving[taskID] != nil }

    // MARK: Small things

    private func set(_ taskID: UUID, _ state: TaskState, _ error: String? = nil) {
        store.update(taskID) { task in
            for i in task.entries.indices where task.entries[i].state != .completed {
                task.entries[i].state = state
                task.entries[i].error = error
            }
        }
    }

    private static func folderName(_ task: DownloadTask) -> String? {
        guard case .object(let state)? = task.engineState, case .string(let name)? = state["folder"], UUID(uuidString: name) != nil else { return nil }
        return name
    }

    private func folder(_ task: DownloadTask) -> URL? { Self.folderName(task).map { root.appendingPathComponent($0, isDirectory: true) } }

    /// Where the recording is, and which film is which file of the task: the app may be ended before they are in place.
    /// By entry: its film's file in the folder, and its own title where it has one.
    private static func state(folder: String, films: [UUID: String], titles: [UUID: String] = [:]) -> JSONValue {
        func named(_ names: [UUID: String]) -> JSONValue { .object(Dictionary(uniqueKeysWithValues: names.map { ($0.key.uuidString, .string($0.value)) })) }
        return .object(["folder": .string(folder), "films": named(films), "titles": named(titles)])
    }

    private func films(_ task: DownloadTask) -> [UUID: String] { names("films", task) }
    private func titles(_ task: DownloadTask) -> [UUID: String] { names("titles", task) }
    private func names(_ key: String, _ task: DownloadTask) -> [UUID: String] {
        guard case .object(let state)? = task.engineState, case .object(let films)? = state[key] else { return [:] }
        return Dictionary(uniqueKeysWithValues: films.compactMap { id, name in
            guard let id = UUID(uuidString: id), case .string(let name) = name else { return nil }
            return (id, name)
        })
    }
}
