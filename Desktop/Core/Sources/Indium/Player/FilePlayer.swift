#if HAS_WEB
import DMCore
import DMMedia
import DMRuntime
import DMWeb
import Foundation
import Observation

/// Plays the files of a task, one after another in the order of its list, also while they download: what plays is fetched first, the
/// next one second (App/Apple/FilePlayer.swift). The film is on a page of the app's own (Player.html), in the web engine: that has the
/// system's codecs, its sound, and a view for any window.
@MainActor @Observable
final class FilePlayer: FilePlaying {
    private struct Entry: Equatable { var id: String, name: String, task: UUID, entry: UUID }
    /// How the player is with what it has now, as the page last said.
    private struct State { var time = 0.0, isPaused = true, isWaiting = false }

    init(_ model: AppModel) { self.model = model }

    private(set) var isOpen = false
    private(set) var keepsRunning = false
    private(set) var isFull = false
    /// How often it was asked to come to the front.
    private(set) var calls = 0
    private(set) var page: (any BrowserPage)?
    var title: String { ((current?.name ?? "") as NSString).deletingPathExtension }

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let server = PlayerPages()
    @ObservationIgnored private var isReady = false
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
    /// Seconds the player has waited for more.
    @ObservationIgnored private var waited = 0
    /// Between two files, and until the page has the next one's beginning.
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var staysPaused = false
    /// The engine could not read the file by itself.
    @ObservationIgnored private var needsStream = false
    @ObservationIgnored private var failures = 0
    /// Where it goes on after it was opened again.
    @ObservationIgnored private var position = 0.0
    /// The same on the clock of a film that grows: what is left out of it changes.
    @ObservationIgnored private var filmTime: Double?
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var ticking: Task<Void, Never>?
    /// What the page is to be told once it is there.
    @ObservationIgnored private var pending: String?

    private static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("indium-player-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true) }
    /// The page's own data: how loud it was.
    private static let profile = UUID(uuidString: "6B0A3F0E-5C1D-4E57-9D3B-2F7C1A94D001")!

    // MARK: Opening and closing

    func play(_ item: TaskFiles.Item, of owner: UUID) {
        guard let model, let file = item.file else { return }
        self.owner = owner
        model.shell.playerOpens()
        if !isOpen {
            isOpen = true
            try? FileManager.default.removeItem(at: Self.folder)
            makePage(model)
            ticking = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    self?.tick()
                }
            }
        }
        calls += 1
        show(Entry(id: item.id, name: item.name, task: file.task, entry: file.entry.id))
    }

    private func makePage(_ model: AppModel) {
        let page = model.platform.web.makePage(model.platform.web.profile(Self.profile), BrowserPageOptions(server: server))
        page.content.listen("player", in: .page) { [weak self] _, message in self?.hear(message.body as? [String: Any] ?? [:]) }
        (isReady, pending, self.page) = (false, nil, page)
        page.load(URL(string: "\(PlayerPages.scheme)://player/")!)
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        opening?.cancel()
        ticking?.cancel()
        letGo()
        page?.content.silence()
        page?.close()
        (page, owner, current, wanted, isStarting, isFull) = (nil, nil, nil, [], false, false)
        model?.coordinator.want([])
        try? FileManager.default.removeItem(at: Self.folder)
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
    }

    private func show(_ entry: Entry) {
        current = entry
        (failures, position, filmTime, staysPaused, wanted, needsStream) = (0, 0, nil, false, [], false)
        open()
    }

    private func open() {
        guard let model, let file else { return }
        opening?.cancel()
        (isStarting, waited) = (true, 0)
        letGo()
        want()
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
                    let folder = Self.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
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

    private func start(_ address: URL, inPieces: Bool) {
        let film: [String: JSONValue] = ["url": .string(address.absoluteString), "inPieces": .bool(inPieces), "at": .number(position), "isPaused": .bool(staysPaused),
                                         "title": .string(title), "isSound": .bool(MediaKind(current?.name ?? "")?.isVideo == false)]
        guard let json = try? JSONEncoder().encode(film) else { return }
        (state, staysPaused) = (State(time: position, isPaused: staysPaused, isWaiting: true), false)
        run("player.open(\(String(decoding: json, as: UTF8.self)))")
    }

    private func run(_ script: String) {
        if isReady { page?.run(script, in: .page, frame: nil) } else { pending = script }
    }

    private func failed(_ error: Error?) {
        guard isOpen, let model, let current else { return }
        failures += 1
        if !needsStream, !(error is ArrivingFileError), !(stream is GrowingMovie) {
            // Its name promised something else, or its codecs are not the engine's.
            needsStream = true
        } else if failures > 4 || error is MediaError || error is ArrivingFileError {
            model.showBanner(error?.localizedDescription ?? L("This file can't be played"))
            return close()
        }
        opening = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, self.current == current else { return }
            openAgain(error?.localizedDescription ?? "failed")
        }
    }

    func socketsMayBeTakenBack() {}

    // MARK: What the page says

    private func hear(_ message: [String: Any]) {
        guard isOpen, let what = message["what"] as? String else { return }
        let time = message["time"] as? Double ?? 0
        switch what {
        case "ready":
            isReady = true
            if let pending { run(pending) }
            pending = nil
            return
        case "full": return full(message["on"] as? Bool ?? false)
        case "step": return next((message["step"] as? Double).map { Int($0) } ?? 0).map(show) ?? ()
        case "failed":
            guard !isStarting || opening != nil else { return }
            return failed(MessageError(message["message"] as? String))
        case "opened": isStarting = false
        case "ended": if !isStarting { return ended() }
        default: break
        }
        guard !isStarting else { return }
        if time > position + 5 { failures = 0 }
        if time > 0 { position = time }
        state = State(time: time, isPaused: message["isPaused"] as? Bool ?? true, isWaiting: message["isWaiting"] as? Bool ?? false)
        changed()
    }

    /// The engine's own words are for nobody but the log.
    private struct MessageError: LocalizedError {
        let message: String?
        init(_ message: String?) {
            self.message = message
            if let message, !message.isEmpty { Kotlin.log("[player] \(message)") }
        }
        var errorDescription: String? { L("This file can't be played") }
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
            next(1).map(show)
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

    // MARK: Its window

    func full(_ on: Bool) {
        isFull = on
        run("player.full(\(on))")
    }

    /// A key the window heard. The page has not, if something else had the focus.
    func key(_ name: String) {
        guard isReady, let word = try? JSONEncoder().encode(name) else { return }
        run("player.pressed(\(String(decoding: word, as: UTF8.self)))")
    }

    private func changed() {
        let runs = isOpen && (isStarting || !state.isPaused)
        guard runs != keepsRunning else { return }
        keepsRunning = runs
        model?.shell.playerChanged()
    }
}

/// The page itself.
@MainActor
final class PlayerPages: PageServer {
    static let scheme = "indium-player"

    func respond(to request: PluginHTTPRequest) async -> PluginHTTPResponse {
        guard request.path == "/" || request.path.isEmpty else { return PluginHTTPResponse(status: 404) }
        let words = (try? JSONEncoder().encode(["none": L("None")])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let page = String(decoding: PackageResources.Player_html, as: UTF8.self).replacingOccurrences(of: "/*WORDS*/{ none: \"None\" }", with: words)
        return PluginHTTPResponse(status: 200, headers: ["content-type": "text/html; charset=utf-8"], body: Data(page.utf8))
    }
}

/// The player's window, for the screens.
struct PlayerScreen: Encodable {
    var title: String
    var view: String?
    var isFull: Bool
    var calls: Int

    @MainActor
    init?(_ player: FilePlayer?) {
        guard let player, player.isOpen else { return nil }
        (title, view, isFull, calls) = (player.title, player.page?.viewID, player.isFull, player.calls)
    }
}
#endif
