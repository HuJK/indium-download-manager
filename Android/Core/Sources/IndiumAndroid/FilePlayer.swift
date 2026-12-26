import DMCore
import DMMedia
import Foundation

/// Plays the files of a task, one after another in the order of its list, also while they download: what plays is fetched
/// first, the next one second (App/Apple/FilePlayer.swift). Android's side has the player and what is seen of it
/// (`FilmPlayer.kt`): it reads most films by itself, from an address of this app's, and the others through FFmpeg.
@MainActor
final class FilePlayer: FilePlaying {
    private struct Entry: Equatable { var id: String, name: String, task: UUID, entry: UUID }
    /// How the player is with what it has now, as it last said.
    private struct State { var time = 0.0, isPaused = true, isWaiting = false }

    init(_ model: AppModel) { self.model = model }

    private(set) var isOpen = false
    private(set) var keepsRunning = false

    private weak var model: AppModel?
    private var state = State()
    private var owner: UUID?
    private var current: Entry?
    /// The last the engines were told: this file, and the next.
    private var wanted: [Entry] = []
    private var stream: (any PlayedStream)?
    private var file: ArrivingFile? {
        guard let model, let current else { return nil }
        return ArrivingFile(model.coordinator, task: current.task, entry: current.entry)
    }
    /// Every opening has a number: what the player still says of an earlier one is not meant.
    private var number = 0
    /// Seconds the player has waited for more.
    private var waited = 0
    /// Between two files, and until the player has the next one's beginning.
    private var isStarting = false
    private var staysPaused = false
    /// The player could not read the file by itself.
    private var needsStream = false
    private var failures = 0
    /// Where it goes on after it was opened again.
    private var position = 0.0
    /// The same on the clock of a film that grows: what is left out of it changes.
    private var filmTime: Double?
    private var opening: Task<Void, Never>?
    private var ticking: Task<Void, Never>?

    private static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Player", isDirectory: true) }

    // MARK: Opening and closing

    func play(_ item: TaskFiles.Item, of owner: UUID) {
        guard let model, let file = item.file else { return }
        self.owner = owner
        model.shell.playerOpens()
        if !isOpen {
            isOpen = true
            // What an earlier run of the app left.
            try? FileManager.default.removeItem(at: Self.folder)
            ticking = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    self?.tick()
                }
            }
        }
        show(Entry(id: item.id, name: item.name, task: file.task, entry: file.entry.id))
        Kotlin.ask("player/show")
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        number += 1
        opening?.cancel()
        ticking?.cancel()
        letGo()
        (owner, current, wanted, isStarting) = (nil, nil, [], false)
        Kotlin.ask("player/close")
        model?.coordinator.want([])
        changed()
    }

    private func letGo() {
        if let stream { Task { await stream.stop() } }
        stream = nil
    }

    // MARK: One file after another

    /// The one after or before, in the list as it is now: files come, go and are moved while others play.
    private func next(_ step: Int) -> Entry? {
        guard let model, let current, let files = owner.flatMap(model.files)?.all().filter({ $0.id == current.id || model.mayPlay($0) }),
              let index = files.firstIndex(where: { $0.id == current.id }), files.indices.contains(index + step) else { return nil }
        let item = files[index + step]
        return item.file.map { Entry(id: item.id, name: item.name, task: $0.task, entry: $0.entry.id) }
    }

    private func want() {
        let now = [current, next(1)].compactMap { $0 }
        guard now.map(\.id) != wanted.map(\.id) else { return }
        wanted = now
        model?.coordinator.want(now.map { ($0.task, $0.entry) })
        Kotlin.ask("player/steps", ["next": .bool(now.count > 1), "previous": .bool(next(-1) != nil)])
    }

    private func show(_ entry: Entry) {
        current = entry
        (failures, position, filmTime, staysPaused, wanted, needsStream) = (0, 0, nil, false, [], false)
        open()
    }

    private func open() {
        guard let model, let current, let file else { return }
        opening?.cancel()
        number += 1
        (isStarting, waited) = (true, 0)
        letGo()
        Kotlin.ask("player/wait", ["number": .number(Double(number)), "title": .string((current.name as NSString).deletingPathExtension), "isSound": .bool(MediaKind(current.name)?.isVideo == false)])
        want()
        changed()
        opening = Task {
            do {
                // Nobody knows how long it becomes: it plays as far as it goes, and on.
                let movie = GrowingMovie(file, from: filmTime)
                if try await file.grows(), let address = try await address(of: movie) {
                    position = await movie.start
                    try Task.checkCancellation()
                    return start(address)
                }
                try Task.checkCancellation()
                if needsStream {
                    let folder = Self.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    if let address = try await address(of: MediaStream(FileTransport(file), core: model.platform.media, folder: folder)) { start(address) }
                } else if let address = try await address(of: FileStream(file)) { start(address) }
            } catch {
                guard !Task.isCancelled else { return }
                failed(error)
            }
        }
    }

    /// The same file, at the same place.
    private func openAgain(_ why: String) {
        if !isStarting { position = state.time }
        filmTime = (stream as? GrowingMovie)?.time(at: position)
        Kotlin.log("[player] opened again at \(Int(position)): \(why)")
        open()
    }

    /// Nil: it is not for this file.
    private func address(of stream: any PlayedStream) async throws -> URL? {
        self.stream = stream
        do {
            let address = try await stream.open()
            try Task.checkCancellation()
            return address
        } catch is GrowingMovie.Unsuitable {
            await stream.stop()
            self.stream = nil
            return nil
        }
    }

    private func start(_ address: URL) {
        (state, staysPaused) = (State(time: position, isPaused: staysPaused, isWaiting: true), false)
        Kotlin.ask("player/open", ["number": .number(Double(number)), "url": .string(address.absoluteString), "at": .number(position), "isPaused": .bool(state.isPaused)])
    }

    private func failed(_ error: Error?) {
        guard isOpen, let model, let current else { return }
        failures += 1
        if !needsStream, !(error is ArrivingFileError), !(stream is GrowingMovie) {
            // Its name promised something else, or its codecs are not this device's.
            needsStream = true
        } else if failures > 4 || error is MediaError || error is ArrivingFileError {
            model.showBanner(error?.localizedDescription ?? L("This file can't be played"))
            return close()
        }
        opening = Task {
            try? await Task.sleep(for: .seconds(failures > 1 ? 1 : 0))
            guard !Task.isCancelled, self.current == current else { return }
            openAgain(error?.localizedDescription ?? "failed")
        }
    }

    /// Android takes none back.
    func socketsMayBeTakenBack() {}

    // MARK: What the player says

    func hear(_ message: [String: JSONValue]) {
        guard isOpen, let what = message["what"]?.stringValue else { return }
        if what == "closed" { return close() }
        if what == "step" { return next(message["step"]?.intValue ?? 0).map(show) ?? () }
        guard message["number"]?.intValue == number else { return }
        switch what {
        case "failed":
            Kotlin.log("[player] \(message["message"]?.stringValue ?? "")")
            return failed(nil)
        case "opened": isStarting = false
        case "ended": if !isStarting { return ended() }
        default: break
        }
        guard !isStarting else { return }
        let time = message["time"]?.numberValue ?? 0
        if time > position + 5 { failures = 0 }
        if time > 0 { position = time }
        state = State(time: time, isPaused: message["isPaused"]?.boolValue ?? true, isWaiting: message["isWaiting"]?.boolValue ?? false)
        changed()
    }

    private func ended() {
        let stream = stream
        Task {
            var goesOn = false, failure: Error?
            if let movie = stream as? GrowingMovie { (goesOn, failure) = await (movie.goesOn, movie.failure) }
            guard !isStarting, self.stream === stream, let file else { return }
            // It became longer than it said, or its download was paused meanwhile.
            if goesOn || failure != nil && file.goesOn { return openAgain("more") }
            if let failure { return failed(failure) }
            if let next = next(1) { return show(next) }
            state.isPaused = true
            changed()
        }
    }

    private func tick() {
        guard isOpen else { return }
        if keepsRunning { model?.shell.playerRuns() }
        want()
        goOnWithNews()
    }

    /// It is opened again where the file became another than it was listed as, and where nothing came of it for long.
    private func goOnWithNews() {
        guard !isStarting, let movie = stream as? GrowingMovie else { return waited = 0 }
        if state.isPaused || state.time < 2 {
            Task {
                guard await movie.looksBack, !isStarting, stream === movie else { return }
                staysPaused = state.isPaused
                openAgain("looks back")
            }
        }
        guard state.isWaiting, !state.isPaused else { return waited = 0 }
        waited += 1
        Task {
            let ahead = await movie.ahead(of: state.time), isWhole = await movie.isWhole, isStuck = await movie.isStuck
            guard isStuck || waited > 30 && (isWhole || ahead > 8), waited > 0, !isStarting, stream === movie else { return }
            openAgain(isStuck ? "changed" : "more")
        }
    }

    private func changed() {
        let runs = isOpen && (isStarting || !state.isPaused)
        guard runs != keepsRunning else { return }
        keepsRunning = runs
        model?.shell.playerChanged()
    }
}
