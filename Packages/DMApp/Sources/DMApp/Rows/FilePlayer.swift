#if canImport(DMMedia)
import DMCore
import DMMedia
import Foundation
import Observation

/// What shows the films, and plays them: it does not know what comes before or after.
@MainActor
protocol FilmScreen: AnyObject {
    /// For films that are made into another form.
    var folder: URL { get }
    /// The user wants to see it.
    func comeToFront()
    /// Another film is on its way. What is still said of the one before is not meant any more.
    func wait(for film: Film)
    func open(_ address: FilmAddress, of film: Film)
    /// Whether there is a film to go on to, and one to go back to.
    func steps(next: Bool, previous: Bool)
    func close()
    func log(_ text: String)
}

struct Film {
    /// Each opening has one of its own, also of the same film: what is said of it comes with that (`FilePlayer.hear`).
    var number: Int
    var title: String
    var isSound: Bool
}

struct FilmAddress {
    var url: URL
    /// A list with pieces, as HLS has it; else a file.
    var inPieces: Bool
    /// Seconds from its beginning.
    var at: Double
    var isPaused: Bool
}

/// Plays the files of a task, one after another in the order of its list, also while they download: what plays is fetched first, the
/// next one second (App/Apple/FilePlayer.swift).
@MainActor @Observable
final class FilePlayer: FilePlaying {
    private struct Entry: Equatable { var id: String, name: String, task: UUID, entry: UUID }
    /// How the film is, as the screen last said.
    private struct State { var time = 0.0, isPaused = true, isWaiting = false }

    init(_ model: AppModel, on screen: any FilmScreen) { (self.model, self.screen) = (model, screen) }

    private(set) var isOpen = false
    private(set) var keepsRunning = false
    var title: String { ((current?.name ?? "") as NSString).deletingPathExtension }

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let screen: any FilmScreen
    @ObservationIgnored private var state = State()
    @ObservationIgnored private var owner: UUID?
    private var current: Entry?
    /// The last the engines were told: this file, and the next.
    @ObservationIgnored private var wanted: [Entry] = []
    @ObservationIgnored private var stream: (any PlayedStream)?
    private var file: ArrivingFile? {
        guard let model, let current else { return nil }
        return ArrivingFile(model.coordinator, task: current.task, entry: current.entry)
    }
    /// Of the opening that is meant now.
    @ObservationIgnored private var number = 0
    private var film: Film { Film(number: number, title: title, isSound: MediaKind(current?.name ?? "")?.isVideo == false) }
    /// Seconds the player has waited for more.
    @ObservationIgnored private var waited = 0
    /// Between two files, and until the screen has the next one's beginning.
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var staysPaused = false
    /// The screen could not read the file by itself.
    @ObservationIgnored private var needsStream = false
    @ObservationIgnored private var failures = 0
    /// Where it goes on after it was opened again.
    @ObservationIgnored private var position = 0.0
    /// The same on the clock of a film that grows: what is left out of it changes.
    @ObservationIgnored private var filmTime: Double?
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var ticking: Task<Void, Never>?

    // MARK: Opening and closing

    func play(_ item: TaskFiles.Item, of owner: UUID) {
        guard let model, let file = item.file else { return }
        self.owner = owner
        model.shell.playerOpens()
        if !isOpen {
            isOpen = true
            // What an earlier run of the app left.
            try? FileManager.default.removeItem(at: screen.folder)
            ticking = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    self?.tick()
                }
            }
        }
        show(Entry(id: item.id, name: item.name, task: file.task, entry: file.entry.id))
        screen.comeToFront()
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        number += 1
        opening?.cancel()
        ticking?.cancel()
        letGo()
        (owner, current, wanted, isStarting) = (nil, nil, [], false)
        screen.close()
        model?.coordinator.want([])
        try? FileManager.default.removeItem(at: screen.folder)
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
        screen.steps(next: now.count > 1, previous: next(-1) != nil)
    }

    private func show(_ entry: Entry) {
        current = entry
        (failures, position, filmTime, staysPaused, wanted, needsStream) = (0, 0, nil, false, [], false)
        open()
    }

    private func open() {
        guard let model, let file else { return }
        opening?.cancel()
        number += 1
        (isStarting, waited) = (true, 0)
        letGo()
        screen.wait(for: film)
        want()
        changed()
        opening = Task {
            do {
                // Nobody knows how long it becomes: it plays as far as it goes, and on.
                let movie = GrowingMovie(file, from: filmTime)
                if try await file.grows(), let address = try await address(of: movie) {
                    position = await movie.start
                    try Task.checkCancellation()
                    return start(address, inPieces: true)
                }
                try Task.checkCancellation()
                if needsStream {
                    let folder = screen.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    if let address = try await address(of: MediaStream(FileTransport(file), core: model.platform.media, folder: folder)) { start(address, inPieces: true) }
                } else if let address = try await address(of: FileStream(file)) { start(address, inPieces: false) }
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
        screen.log("[player] opened again at \(Int(position)): \(why)")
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

    private func start(_ address: URL, inPieces: Bool) {
        (state, staysPaused) = (State(time: position, isPaused: staysPaused, isWaiting: true), false)
        screen.open(FilmAddress(url: address, inPieces: inPieces, at: position, isPaused: state.isPaused), of: film)
    }

    private func failed(_ error: Error?) {
        guard isOpen, let model, let current else { return }
        failures += 1
        if !needsStream, !(error is ArrivingFileError), !(stream is GrowingMovie) {
            // Its name promised something else, or its codecs are not the screen's.
            needsStream = true
        } else if failures > 4 || error is MediaError || error is ArrivingFileError {
            model.showBanner(error?.localizedDescription ?? L("This file can't be played"))
            return close()
        }
        opening = Task {
            // At once the first time.
            try? await Task.sleep(for: .seconds(failures > 1 ? 1 : 0))
            guard !Task.isCancelled, self.current == current else { return }
            openAgain(error?.localizedDescription ?? "failed")
        }
    }

    func socketsMayBeTakenBack() {}

    // MARK: What the screen says

    /// `what`: "closed" and "step" (`step`: how many further) are the user's. The others are of the film with this `number`: "opened",
    /// "ended", "failed" (`message`: for the log), and anything else when something changed; with `time`, `isPaused` and `isWaiting`.
    func hear(_ message: [String: JSONValue]) {
        guard isOpen, let what = message["what"]?.stringValue else { return }
        if what == "closed" { return close() }
        if what == "step" { return next(message["step"]?.intValue ?? 0).map(show) ?? () }
        guard message["number"]?.intValue == number else { return }
        switch what {
        case "failed":
            screen.log("[player] \(message["message"]?.stringValue ?? "")")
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
#endif
