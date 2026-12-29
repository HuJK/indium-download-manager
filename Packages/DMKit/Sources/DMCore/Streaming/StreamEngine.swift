import Foundation

/// What a stream needs from the platform (plan section 11): AES-128 decryption, and other containers (MPEG-TS) as
/// fragmented MP4, without re-encoding. Without it only unencrypted fragmented-MP4 streams can be saved.
public protocol StreamMediaTools: Sendable {
    func decryptAES128CBC(_ data: Data, key: Data, iv: Data) throws -> Data
    /// Picture and sound of a segment as a fragmented MP4, every frame at the time it had.
    func fragment(_ input: URL, to output: URL) async throws
}

/// `builtin/hls`: HLS playlists and DASH manifests (plan section 11). The playlists, keys and
/// segments are delegated transfers (a background URLSession on Apple platforms), so a stream keeps
/// downloading while the app is suspended.
///
/// A segment goes into the film as soon as it is here, wherever its place is (`RecordedFile`), and is deleted: so the film
/// can be played while it comes, from any place, and nothing is left to join in the end. The playlist says how long all of
/// it is, and what is watched is fetched first. What the engine has learnt is saved with the task, so a restart goes on
/// where it was.
@MainActor
public final class StreamEngine: DownloadEngine {
    public nonisolated let ref = EngineRef.hls
    public weak var coordinator: TaskCoordinator?
    public var tools: StreamMediaTools?
    /// Segments fetched at the same time.
    public var concurrency = 4
    /// Tries per segment before the task fails.
    public var attempts = 3

    private let store: TaskStore
    private var jobs: [UUID: Job] = [:]

    public init(store: TaskStore, tools: StreamMediaTools?) {
        self.store = store
        self.tools = tools
    }

    private var host: EngineHost? { coordinator }

    // MARK: Plan (saved with the task)

    struct Plan: Codable, Equatable {
        enum Stage: String, Codable { case manifests, parts }
        var stage: Stage = .manifests
        /// Playlists and manifests to read: the first one, then a variant and its audio.
        var manifests: [Manifest] = []
        var tracks: [Track] = []
        var output: String
        var finished: Set<String> = []
        var sizes: [String: Int64] = [:]
        /// Segments that are in the film; and those that were no media, however often they were fetched.
        var written: Set<String> = []
        var lost: Set<String> = []
        /// From the clock of the segments to the film's, by track and discontinuity.
        var offsets: [String: Double] = [:]
        /// How long the film is, as the playlist says.
        var seconds = 0.0
    }

    struct Manifest: Codable, Equatable {
        var file: String
        var request: TaskRequest
        /// `main` (the link itself), `media` (a variant with its audio inside), `video`, `audio`.
        var role: String
        /// It is the beginning of a file that is a whole track: with the index of its pieces.
        var isIndex = false
        var read = false
    }

    struct Track: Codable, Equatable {
        /// `media`, `video` or `audio`.
        var role: String
        /// What segments need: initialization segments and keys, by file.
        var needs: [String: TaskRequest] = [:]
        /// In the order of the film.
        var parts: [Part] = []
    }

    /// A segment.
    struct Part: Codable, Equatable {
        var file: String
        var request: TaskRequest
        /// Files in `needs`.
        var map: String?
        var key: String?
        var iv: Data?
        /// Its place in the film as the playlist says, in seconds, and between which discontinuities it is.
        var at: Double
        var seconds: Double
        var group = 0
        /// Where it really ended, once it is in the film.
        var end: Double?
    }

    private final class Job {
        var plan: Plan
        let folder: URL
        var inFlight: [UUID: String] = [:]
        var received: [String: Int64] = [:]
        var tries: [String: Int] = [:]
        var stopped = false
        var lastSave = Date.distantPast
        /// Where the segments are: track and place.
        var places: [String: (track: Int, part: Int)] = [:]
        /// Up to here every segment of a track was asked for.
        var front: [Int] = []
        /// Segments that are here and not in the film yet.
        var arrived: [String] = []
        var film: RecordedFile?
        /// Something is put into the film, or it is opened or finished.
        var isWriting = false
        var finishing: Task<Void, Never>?
        init(plan: Plan, folder: URL) {
            (self.plan, self.folder) = (plan, folder)
            index()
        }

        func index() {
            places = [:]
            for (t, track) in plan.tracks.enumerated() { for (i, part) in track.parts.enumerated() { places[part.file] = (t, i) } }
            front = plan.tracks.map { _ in 0 }
            arrived = plan.tracks.flatMap(\.parts).map(\.file).filter { plan.finished.contains($0) && !isOver($0) }
        }

        func isOver(_ file: String) -> Bool { plan.written.contains(file) || plan.lost.contains(file) }
        var output: URL { folder.appendingPathComponent(plan.output) }
        func url(_ file: String) -> URL { folder.appendingPathComponent(file) }
    }

    /// Films that are not finished: what is there of them, also while the task is paused.
    private var films: [UUID: (file: RecordedFile, times: FilmTimes)] = [:]
    /// Films that are being closed: nobody else may open them yet.
    private var closing: [UUID: Task<Void, Never>] = [:]
    /// What is watched, in seconds, the most urgent first.
    private var watched: [UUID: [Range<Double>]] = [:]

    /// The working folder for playlists, keys and segments (no leading dot: task paths drop it).
    nonisolated static let work = "stream-parts"

    nonisolated static func encode(_ plan: Plan) -> JSONValue? {
        (try? JSONEncoder().encode(plan)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }

    nonisolated static func decode(_ value: JSONValue) throws -> Plan {
        try JSONDecoder().decode(Plan.self, from: try JSONEncoder().encode(value))
    }

    // MARK: Contract

    public func start(_ message: EngineStart) {
        guard let task = store.task(message.taskID) else { return }
        if let old = jobs[message.taskID] {
            old.stopped = true
            close(message.taskID, old)
        }
        let request = message.descriptor.plainRequests.first ?? task.entries.first?.request
        var plan: Plan
        if message.again.isEmpty, let saved = message.savedState.flatMap({ try? Self.decode($0) }) {
            plan = saved
        } else if let request {
            plan = Plan(output: Self.outputName(task: task, descriptor: message.descriptor))
            plan.manifests = [Manifest(file: Self.work + "/manifest-0", request: request, role: "main")]
        } else {
            host?.engine(message.taskID, state: .failed(L("There is no stream address")))
            return
        }
        let job = Job(plan: plan, folder: message.folder)
        // What the transfer service says about this task's transfers (they may have gone on while
        // the engine was not running).
        var latest: [String: TransferStatus] = [:]
        for status in message.transfers { latest[status.file] = status }
        for (file, status) in latest where !plan.finished.contains(file) {
            switch status.phase {
            case .finished where FileManager.default.fileExists(atPath: message.folder.appendingPathComponent(file).path):
                job.plan.finished.insert(file)
                job.plan.sizes[file] = status.receivedBytes
            case .running:
                job.inFlight[status.id] = file
                job.received[file] = status.receivedBytes
            default:
                break
            }
        }
        // The film is gone, or never began: from the first segment on.
        if !job.plan.written.isEmpty, !FileManager.default.fileExists(atPath: job.output.path) {
            job.plan.finished.subtract(job.plan.written)
            (job.plan.written, job.plan.offsets) = ([], [:])
        }
        // Written, or taken away, after the plan was last saved: once more. The film takes nothing twice.
        job.plan.finished = job.plan.finished.filter { job.plan.written.contains($0) || FileManager.default.fileExists(atPath: job.url($0).path) }
        job.index()
        jobs[message.taskID] = job
        rename(message.taskID, to: job.plan.output)
        host?.engine(message.taskID, state: .running)
        // Playlists that arrived while the engine was away.
        for i in job.plan.manifests.indices where !job.plan.manifests[i].read && job.plan.finished.contains(job.plan.manifests[i].file) {
            guard read(message.taskID, job, manifest: i) else { return }
        }
        if !job.plan.written.isEmpty { open(message.taskID, job) }
        write(message.taskID)
        pump(message.taskID)
    }

    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID), let coordinator else { return }
        start(coordinator.startMessage(for: task))
    }

    public func pause(_ taskID: UUID) {
        halt(taskID, removing: false)
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground].contains(task.entries[i].state) { task.entries[i].state = .paused }
        }
    }

    /// Stops the task and takes its record away, as the other engines do; the working folder goes
    /// always (it only holds parts), the finished file only when asked.
    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        halt(taskID, removing: true)
        guard let coordinator else { return }
        films[taskID] = nil
        watched[taskID] = nil
        if let task = coordinator.store.task(taskID) {
            let folder = coordinator.folder(for: task), closing = closing.removeValue(forKey: taskID)
            var left = [folder.appendingPathComponent(Self.work)]
            // The film as far as it came. A finished one has been put in its place.
            if let plan = task.engineState.flatMap({ try? Self.decode($0) }) { left.append(folder.appendingPathComponent(plan.output)) }
            left.forEach { $0.discard() }
            // What was still being written.
            if let closing { Task { await closing.value; left.forEach { $0.discard() } } }
            if deleteFiles, let root = coordinator.layout?.root(for: task) {
                for case let saved? in task.entries.map(\.savedPath) {
                    root.appendingPathComponent(saved).discard()
                }
            }
        }
        coordinator.store.remove(taskID)
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        switch reason {
        case .pause: pause(taskID)
        case .cancel(let deleteFiles): cancel(taskID, deleteFiles: deleteFiles)
        // Segments are delegated transfers: they go on without the app.
        case .background: break
        }
    }

    public func transferEvent(_ taskID: UUID, _ event: TransferEvent) {
        guard let job = jobs[taskID], !job.stopped else { return }
        switch event {
        case .progress(let id, let received, _):
            if let file = job.inFlight[id] { job.received[file] = received }
            report(taskID, job)
        case .finished(let id, let file):
            job.inFlight[id] = nil
            job.received[file] = nil
            job.plan.finished.insert(file)
            job.plan.sizes[file] = (try? FileManager.default.attributesOfItem(atPath: job.folder.appendingPathComponent(file).path)[.size] as? Int64) ?? 0
            if let i = job.plan.manifests.firstIndex(where: { $0.file == file }) {
                guard read(taskID, job, manifest: i) else { return }
            }
            if job.places[file] != nil { job.arrived.append(file) }
            save(taskID, job, force: job.plan.manifests.contains { $0.file == file })
            report(taskID, job)
            write(taskID)
            pump(taskID)
        case .failed(let id, let file, let message):
            job.inFlight[id] = nil
            job.received[file] = nil
            if again(file, job) { pump(taskID) } else {
                fail(taskID, L("Download failed (\(name(of: file, job))): \(message)"))
            }
        }
    }

    /// Whether it is worth another try.
    private func again(_ file: String, _ job: Job) -> Bool {
        job.tries[file, default: 0] += 1
        guard job.tries[file]! < attempts else { return false }
        if let place = job.places[file] { job.front[place.track] = min(job.front[place.track], place.part) }
        return true
    }

    private func name(of file: String, _ job: Job) -> String {
        let request = job.places[file].map { job.plan.tracks[$0.track].parts[$0.part].request }
            ?? job.plan.manifests.first { $0.file == file }?.request ?? job.plan.tracks.lazy.compactMap { $0.needs[file] }.first
        return request?.url.lastPathComponent ?? file
    }

    // MARK: Work

    private func halt(_ taskID: UUID, removing: Bool) {
        guard let job = jobs[taskID] else { return }
        job.stopped = true
        for id in job.inFlight.keys { host?.engine(taskID, cancelTransfer: id) }
        job.inFlight = [:]
        if !removing { save(taskID, job, force: true) }
        close(taskID, job)
    }

    /// The film stays readable as far as it is.
    private func close(_ taskID: UUID, _ job: Job) {
        jobs[taskID] = nil
        jobs.keys.forEach(pump)
        guard let film = job.film else { return }
        let before = closing[taskID], finishing = job.finishing
        closing[taskID] = Task {
            await before?.value
            await finishing?.value
            await film.close()
        }
    }

    private func fail(_ taskID: UUID, _ message: String) {
        guard let job = jobs[taskID] else { return }
        job.stopped = true
        for id in job.inFlight.keys { host?.engine(taskID, cancelTransfer: id) }
        save(taskID, job, force: true)
        close(taskID, job)
        host?.engine(taskID, state: .failed(message))
    }

    /// Asks for the next playlists and segments, and finishes the film when all of it is there.
    private func pump(_ taskID: UUID) {
        guard let job = jobs[taskID], !job.stopped else { return }
        let busy = Set(job.inFlight.values)
        switch job.plan.stage {
        case .manifests:
            for manifest in job.plan.manifests where !job.plan.finished.contains(manifest.file) && !busy.contains(manifest.file) {
                order(taskID, job, request: manifest.request, file: manifest.file)
            }
        case .parts:
            // While another film is watched, it has the connections.
            let yields = watched.contains { $0.key != taskID && jobs[$0.key] != nil }
            while job.inFlight.count < (yields ? 1 : concurrency), let (file, request, isUrgent) = next(taskID, job) {
                order(taskID, job, request: request, file: file, isUrgent: isUrgent)
                guard jobs[taskID] === job, !job.stopped else { return }
            }
            if job.inFlight.isEmpty, job.arrived.isEmpty, !job.isWriting { finish(taskID, job) }
        }
    }

    /// What to fetch next: how every track begins, what is watched, then in the order of the film. What a segment needs
    /// comes before it.
    private func next(_ taskID: UUID, _ job: Job) -> (file: String, request: TaskRequest, isUrgent: Bool)? {
        let busy = Set(job.inFlight.values), plan = job.plan
        func isOpen(_ file: String) -> Bool { !plan.finished.contains(file) && !plan.lost.contains(file) && !busy.contains(file) }
        func wants(_ track: Track, _ part: Part) -> (String, TaskRequest)? {
            guard isOpen(part.file) else { return nil }
            for case let need? in [part.map, part.key] where isOpen(need) { if let request = track.needs[need] { return (need, request) } }
            return (part.file, part.request)
        }
        // Segments that are here and wait for something.
        for file in job.arrived {
            let place = job.places[file]!, track = plan.tracks[place.track], part = track.parts[place.part]
            for case let need? in [part.map, part.key] where isOpen(need) { if let request = track.needs[need] { return (need, request, true) } }
        }
        for track in plan.tracks { if let first = track.parts.first, let (file, request) = wants(track, first) { return (file, request, true) } }
        for time in watched[taskID] ?? [] {
            // By time, whatever track: a picture is of no use without its sound.
            var next: (at: Double, file: (String, TaskRequest))?
            for track in plan.tracks {
                // The first one that ends after the time.
                var low = 0, high = track.parts.count
                while low < high {
                    let middle = (low + high) / 2
                    if track.parts[middle].at + track.parts[middle].seconds > time.lowerBound { high = middle } else { low = middle + 1 }
                }
                while low < track.parts.count, track.parts[low].at < time.upperBound {
                    if let file = wants(track, track.parts[low]) {
                        let at = max(time.lowerBound, track.parts[low].at)
                        if next.map({ at < $0.at }) ?? true { next = (at, file) }
                        break
                    }
                    low += 1
                }
            }
            if let next { return (next.file.0, next.file.1, true) }
        }
        var best: (track: Int, at: Double)?
        for (t, track) in plan.tracks.enumerated() {
            while job.front[t] < track.parts.count, !isOpen(track.parts[job.front[t]].file) { job.front[t] += 1 }
            if job.front[t] < track.parts.count, best.map({ track.parts[job.front[t]].at < $0.at }) ?? true { best = (t, track.parts[job.front[t]].at) }
        }
        return best.flatMap { wants(plan.tracks[$0.track], plan.tracks[$0.track].parts[job.front[$0.track]]) }.map { ($0.0, $0.1, false) }
    }

    private func order(_ taskID: UUID, _ job: Job, request: TaskRequest, file: String, isUrgent: Bool = false) {
        do {
            let id = try host?.engine(taskID, transfer: TransferOrder(request: .request(request), file: file, isUrgent: isUrgent))
            if let id { job.inFlight[id] = file }
        } catch {
            fail(taskID, error.told)
        }
    }

    /// A playlist or manifest arrived: work out what to fetch next. Returns false when the task failed.
    private func read(_ taskID: UUID, _ job: Job, manifest index: Int) -> Bool {
        let manifest = job.plan.manifests[index]
        job.plan.manifests[index].read = true
        let url = job.folder.appendingPathComponent(manifest.file)
        if manifest.isIndex {
            readIndex(job, manifest)
            return begin(taskID, job)
        }
        guard let data = try? Data(contentsOf: url) else {
            fail(taskID, L("Couldn't read the playlist"))
            return false
        }
        let base = manifest.request.url
        let options = store.task(taskID)?.effectiveDescriptor.options ?? [:]
        let height = options["height"].flatMap { value -> Int? in
            if case .number(let n) = value { return Int(n) }
            if case .string(let s) = value { return Int(s.filter(\.isNumber)) }
            return nil
        }
        do {
            if Self.looksLikeDASH(data) {
                let mpd = try DASHManifest.parse(data, base: base)
                let choice = mpd.choose(height: height)
                for (role, rep) in [("video", choice.video), ("audio", choice.audio)] {
                    guard let rep else { continue }
                    if let end = rep.indexEnd, rep.segments.count == 1 {
                        // One file: its index says where its segments are.
                        var request = derived(manifest.request, rep.segments[0])
                        request.headers["Range"] = "bytes=0-\(end)"
                        job.plan.manifests.append(Manifest(file: "\(Self.work)/manifest-\(job.plan.manifests.count)", request: request, role: role, isIndex: true))
                        job.plan.seconds = max(job.plan.seconds, rep.seconds)
                        continue
                    }
                    var track = Track(role: role)
                    let map = rep.initialization.map { url in
                        track.needs["\(Self.work)/\(role)/init"] = derived(manifest.request, url)
                        return "\(Self.work)/\(role)/init"
                    }
                    for (i, segment) in rep.segments.enumerated() {
                        let next = i + 1 < rep.starts.count ? rep.starts[i + 1] : max(rep.seconds, rep.starts[i])
                        track.parts.append(Part(file: String(format: "%@/%@/%06d", Self.work, role, i), request: derived(manifest.request, segment), map: map,
                                                at: rep.starts[i], seconds: max(0, next - rep.starts[i])))
                    }
                    job.plan.tracks.append(track)
                }
            } else {
                guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                    throw HLSPlaylist.ParseError.notAPlaylist
                }
                switch try HLSPlaylist.parse(text, base: base) {
                case .master(let master):
                    guard let variant = master.choose(height: height) else { throw HLSPlaylist.ParseError.empty }
                    let audio = master.audio(for: variant)
                    let n = job.plan.manifests.count
                    job.plan.manifests.append(Manifest(file: "\(Self.work)/manifest-\(n)", request: derived(manifest.request, variant.url),
                                                       role: audio == nil ? "media" : "video"))
                    if let audioURL = audio?.url {
                        job.plan.manifests.append(Manifest(file: "\(Self.work)/manifest-\(n + 1)",
                                                           request: derived(manifest.request, audioURL), role: "audio"))
                    }
                case .media(let media):
                    guard media.ended else { throw StreamError.live }
                    job.plan.tracks.append(try track(media, role: manifest.role == "main" ? "media" : manifest.role, from: manifest.request))
                }
            }
        } catch {
            fail(taskID, error.told)
            return false
        }
        return begin(taskID, job)
    }

    /// Once every playlist is read. Returns false when the task failed.
    private func begin(_ taskID: UUID, _ job: Job) -> Bool {
        if job.plan.manifests.allSatisfy(\.read) {
            // The picture first, whichever playlist came first.
            job.plan.tracks = job.plan.tracks.filter { !$0.parts.isEmpty && $0.role != "audio" } + job.plan.tracks.filter { !$0.parts.isEmpty && $0.role == "audio" }
            guard !job.plan.tracks.isEmpty else {
                fail(taskID, L("The stream has no segments to download"))
                return false
            }
            job.plan.stage = .parts
            job.plan.seconds = max(job.plan.seconds, job.plan.tracks.compactMap(\.parts.last).map { $0.at + $0.seconds }.max() ?? 0)
            job.index()
        }
        return true
    }

    /// The beginning of a file that is a whole track. Without an index in it, or from a server that gives no pieces, the
    /// file is one segment.
    private func readIndex(_ job: Job, _ manifest: Manifest) {
        var whole = manifest.request
        whole.headers["Range"] = nil
        var track = Track(role: manifest.role)
        let role = manifest.role, url = job.url(manifest.file), end = manifest.request.headers["Range"].flatMap { $0.split(separator: "-").last }.flatMap { Int64($0) } ?? 0
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        if size <= end + 1, let data = try? Data(contentsOf: url), let index = SegmentIndex(data) {
            // It begins with what its segments need.
            let map = "\(Self.work)/\(role)/init"
            track.needs[map] = manifest.request
            try? FileManager.default.createDirectory(at: job.url(map).deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? url.move(to: job.url(map))) != nil { job.plan.finished.insert(map) }
            for (i, piece) in index.pieces.enumerated() {
                var request = whole
                request.headers["Range"] = "bytes=\(piece.bytes.lowerBound)-\(piece.bytes.upperBound)"
                track.parts.append(Part(file: String(format: "%@/%@/%06d", Self.work, role, i), request: request, map: map, at: piece.at, seconds: piece.seconds))
            }
        } else {
            track.parts = [Part(file: "\(Self.work)/\(role)/000000", request: whole, at: 0, seconds: job.plan.seconds)]
        }
        job.plan.tracks.append(track)
    }

    private func track(_ media: HLSMedia, role: String, from request: TaskRequest) throws -> Track {
        var track = Track(role: role), keys: [URL: String] = [:], lastMap: HLSMap?, map: String?, at = 0.0, group = 0
        for (i, segment) in media.segments.enumerated() {
            if let found = segment.map, found != lastMap {
                var r = derived(request, found.url)
                if let range = found.range { r.headers["Range"] = range.header }
                map = "\(Self.work)/\(role)/init-\(track.needs.count)"
                track.needs[map!] = r
                lastMap = found
            }
            var keyFile: String?
            var iv: Data?
            if let key = segment.key {
                guard key.method == "AES-128", let url = key.url else { throw StreamError.unsupportedKey(key.method) }
                keyFile = keys[url] ?? "\(Self.work)/\(role)/key-\(keys.count)"
                keys[url] = keyFile
                track.needs[keyFile!] = derived(request, url)
                iv = key.iv(sequence: segment.sequence)
            }
            var r = derived(request, segment.url)
            if let range = segment.range { r.headers["Range"] = range.header }
            if segment.discontinuity, i > 0 { group += 1 }
            track.parts.append(Part(file: String(format: "%@/%@/%06d", Self.work, role, i), request: r, map: map, key: keyFile, iv: iv,
                                    at: at, seconds: segment.duration, group: group))
            at += segment.duration
        }
        return track
    }

    /// A request for a URL the stream named: the first request's headers and login, without its range.
    private func derived(_ request: TaskRequest, _ url: URL) -> TaskRequest {
        var headers = request.headers
        headers["Range"] = nil
        return TaskRequest(url: url, headers: headers, cookies: request.cookies)
    }

    // MARK: The film

    /// Puts the next segment that is here into the film. One at a time: they go into one file.
    private func write(_ taskID: UUID) {
        guard let job = jobs[taskID], !job.stopped, !job.isWriting, job.plan.stage == .parts else { return }
        guard let film = job.film else {
            // The film's head names every track, so all of them begin first.
            let begins = job.plan.tracks.allSatisfy { track in track.parts.first.map { job.plan.finished.contains($0.file) || job.isOver($0.file) } ?? true }
            if begins, !job.arrived.isEmpty { open(taskID, job) }
            return
        }
        let ready = job.arrived.indices.filter { index in
            let place = job.places[job.arrived[index]]!, part = job.plan.tracks[place.track].parts[place.part]
            return [part.map, part.key].allSatisfy { $0.map(job.plan.finished.contains) ?? true }
        }
        // The film begins where its picture does: the others wait for that, as long as it may still come.
        let begin = job.plan.offsets.isEmpty ? job.plan.tracks.first?.parts.first?.file : nil
        let waits = begin.map { !job.isOver($0) } ?? false
        guard let index = waits ? ready.first(where: { job.arrived[$0] == begin }) : ready.first else { return }
        let file = job.arrived.remove(at: index), place = job.places[file]!, part = job.plan.tracks[place.track].parts[place.part]
        job.isWriting = true
        let tools = tools, folder = job.folder
        Task { [weak self] in
            do {
                let ready = try await Task.detached { try await Self.prepare(part, in: folder, tools: tools) }.value
                guard let self, jobs[taskID] === job, !job.stopped else { return }
                if let ready {
                    let offset = offset(of: part, in: place.track, job, ready)
                    try await film.add(ready.files, buffer: place.track, offset: offset)
                    // Stopped meanwhile: the plan is saved without it, so it stays for the next time.
                    guard jobs[taskID] === job, !job.stopped else { return }
                    job.plan.tracks[place.track].parts[place.part].end = ready.span.upperBound + offset
                }
                job.plan.written.insert(file)
                try? FileManager.default.removeItem(at: job.url(file))
                wrote(taskID, job)
            } catch {
                self?.unusable(file, taskID, job, error)
            }
        }
    }

    /// The film, as far as it came before.
    private func open(_ taskID: UUID, _ job: Job) {
        let film = RecordedFile(job.output), before = closing[taskID], roles = job.plan.tracks.map(\.role), isNew = job.plan.written.isEmpty
        (job.film, job.isWriting) = (film, true)
        Task { [weak self] in
            await before?.value
            guard let self, jobs[taskID] === job, !job.stopped else { return }
            // Something of an earlier try.
            if isNew { try? FileManager.default.removeItem(at: job.output) }
            for (buffer, role) in roles.enumerated() { film.open(buffer: buffer, type: "video/mp4", takes: role == "media" ? nil : role == "video") }
            do { try await film.goOn() } catch {
                guard jobs[taskID] === job, !job.stopped else { return }
                return fail(taskID, L("Couldn't join: \(error.told)"))
            }
            guard jobs[taskID] === job, !job.stopped else { return }
            show(taskID, job)
            wrote(taskID, job)
        }
    }

    private func wrote(_ taskID: UUID, _ job: Job) {
        guard jobs[taskID] === job, !job.stopped else { return }
        job.isWriting = false
        save(taskID, job)
        report(taskID, job)
        write(taskID)
        pump(taskID)
    }

    /// A segment that cannot be read is fetched again. In the end the film goes without it, unless nothing came so far.
    private func unusable(_ file: String, _ taskID: UUID, _ job: Job, _ error: any Error) {
        guard jobs[taskID] === job, !job.stopped else { return }
        // These are nothing a second try could change; nor is a full disk.
        let isFinal = error is StreamError || error is RecordedFile.Failure || (error as NSError).domain == NSCocoaErrorDomain || (error as NSError).domain == NSPOSIXErrorDomain
        guard !isFinal, !(error is CancellationError) else { return fail(taskID, L("Couldn't join: \(error.told)")) }
        try? FileManager.default.removeItem(at: job.url(file))
        job.plan.finished.remove(file)
        job.plan.sizes[file] = nil
        if !again(file, job) {
            guard !job.plan.written.isEmpty else { return fail(taskID, L("Couldn't join: \(error.told)")) }
            job.plan.lost.insert(file)
            show(taskID, job)
        }
        wrote(taskID, job)
    }

    /// Where the segment's own time 0 is in the film. Its place in the playlist says about where it belongs, and the clock
    /// of its neighbours exactly.
    private func offset(of part: Part, in track: Int, _ job: Job, _ ready: Ready) -> Double {
        // How far the film is from the playlist's times by then (they are rounded).
        let parts = job.plan.tracks[track].parts, index = job.places[part.file]!.part
        let near = parts[..<index].last { $0.end != nil }, drift = near.map { $0.end! - $0.at - $0.seconds } ?? 0
        let at = part.at + drift, from = ready.span.lowerBound
        // Its clock begins with it: right after the one before.
        if ready.hasOwnClock { return at - from }
        let role = job.plan.tracks[track].role, key = "\(role)/\(part.group)"
        func fits(_ offset: Double, _ slack: Double) -> Bool { abs(from + offset - at) <= slack }
        if let known = job.plan.offsets[key], fits(known, max(5, 0.05 * (part.at - (near.map { $0.at } ?? 0)))) { return known }
        // Picture and sound of a stream have one clock.
        let other = job.plan.tracks.lazy.filter { $0.role != role }.compactMap { job.plan.offsets["\($0.role)/\(part.group)"] }.first { fits($0, 2) }
        let offset = other ?? at - from
        job.plan.offsets[key] = offset
        return offset
    }

    struct Ready: Sendable {
        /// What goes into the film, one after another.
        var files: [URL]
        /// On its own clock.
        var span: Range<Double>
        /// Every segment begins at 0 (raw sound).
        var hasOwnClock: Bool
    }

    /// Decrypts a segment and makes it one that a film takes. Nil: there is nothing in it. Runs off the main actor.
    nonisolated static func prepare(_ part: Part, in folder: URL, tools: StreamMediaTools?) async throws -> Ready? {
        let fm = FileManager.default, work = folder.appendingPathComponent(Self.work)
        var segment = folder.appendingPathComponent(part.file)
        if let key = part.key {
            guard let tools else { throw StreamError.needsTools(L("Decrypt")) }
            let key = try Data(contentsOf: folder.appendingPathComponent(key))
            guard key.count == 16 else { throw StreamError.badKey }
            let data = try tools.decryptAES128CBC(try Data(contentsOf: segment), key: key, iv: part.iv ?? Data(count: 16))
            segment = work.appendingPathComponent("clear")
            try data.write(quickly: segment)
        }
        guard let size = try fm.attributesOfItem(atPath: segment.path)[.size] as? Int64, size > 0 else { return nil }
        let map = part.map.map(folder.appendingPathComponent)
        let files = (map.map { [$0] } ?? []) + [segment]
        if let span = try MovieSegment.read(files).span { return Ready(files: files, span: span, hasOwnClock: false) }
        // Another container.
        guard let tools else { throw StreamError.needsTools(L("Convert to MP4")) }
        let handle = try FileHandle(forReadingFrom: segment)
        let head = [UInt8](try handle.read(upToCount: 1 << 16) ?? Data())
        try handle.close()
        var input = segment
        if let map {
            input = work.appendingPathComponent("whole")
            try (Data(contentsOf: map) + Data(contentsOf: segment)).write(quickly: input)
        } else if let start = Self.transportStart(head), start > 0 {
            // Something was put before it (a picture's head, so that it passes for one).
            input = work.appendingPathComponent("whole")
            try Data(contentsOf: segment).dropFirst(start).write(quickly: input)
        }
        let output = work.appendingPathComponent("segment.mp4")
        try? fm.removeItem(at: output)
        do {
            try await RunLabel.$current.withValue(RunLabel("ffmpeg", plugin: EngineRef.hls.id)) { try await tools.fragment(input, to: output) }
        } catch is CancellationError { throw CancellationError() } catch {
            // What it says does not tell a full disk from a segment that cannot be read: this does.
            try Data(contentsOf: input).write(quickly: output)
            try? fm.removeItem(at: output)
            throw error
        }
        guard let span = try MovieSegment.read([output]).span else { return nil }
        let isRaw = head.starts(with: Array("ID3".utf8)) || (head.count > 1 && head[0] == 0xff && head[1] & 0xf6 == 0xf0)
        return Ready(files: [output], span: span, hasOwnClock: isRaw)
    }

    /// Where the packets of a transport stream begin; nil: it is none.
    nonisolated static func transportStart(_ head: [UInt8]) -> Int? {
        head.indices.first { i in head[i] == 0x47 && i + 188 * 3 < head.count && (1...3).allSatisfy { head[i + 188 * $0] == 0x47 } }
    }

    /// Nothing is missing: the film gets its index, and is an ordinary MP4.
    private func finish(_ taskID: UUID, _ job: Job) {
        guard let film = job.film else { return fail(taskID, L("Couldn't join: \(StreamError.nothing.localizedDescription)")) }
        job.isWriting = true
        save(taskID, job, force: true)
        let result = Task<Result<RecordedFile.Contents, any Error>, Never> { do { return .success(try await film.finish()) } catch { return .failure(error) } }
        job.finishing = Task { _ = await result.value }
        Task { [weak self] in
            let made = await result.value
            self?.finished(taskID, job, made)
        }
    }

    private func finished(_ taskID: UUID, _ job: Job, _ result: Result<RecordedFile.Contents, any Error>) {
        guard jobs[taskID] === job, !job.stopped else { return }
        switch result {
        case .success(let made):
            jobs[taskID] = nil
            (films[taskID], watched[taskID], closing[taskID]) = (nil, nil, nil)
            jobs.keys.forEach(pump)
            try? FileManager.default.removeItem(at: job.folder.appendingPathComponent(Self.work))
            host?.engine(taskID, files: [EngineFileInfo(path: job.plan.output, size: made.bytes, receivedBytes: made.bytes)])
            host?.engine(taskID, progress: EngineProgress(receivedBytes: made.bytes, expectedBytes: made.bytes))
            host?.engine(taskID, save: .null)
            host?.engine(taskID, state: .completed)
        case .failure(let error):
            fail(taskID, L("Couldn't join: \(error.told)"))
        }
    }

    // MARK: Played on the way

    public var playsUnfinished: Bool { true }
    public var handles: Set<EngineAbility> { [.again] }

    private func show(_ taskID: UUID, _ job: Job) {
        guard let film = job.film, job.plan.seconds > 0 else { return }
        film.lasts(job.plan.seconds)
        let lost = job.plan.lost.compactMap { job.places[$0] }.map { job.plan.tracks[$0.track].parts[$0.part] }.map { $0.at..<($0.at + max(0.001, $0.seconds)) }
        films[taskID] = (film, FilmTimes(span: 0..<job.plan.seconds, lost: lost.sorted { $0.lowerBound < $1.lowerBound }))
    }

    public func readable(_ taskID: UUID, _ entryID: UUID, from offset: Int64) -> ReadablePart? {
        guard let film = films[taskID]?.file, film.contents.bytes > offset else { return nil }
        return ReadablePart(file: film.url, bytes: film.contents.bytes - offset)
    }

    public func film(_ taskID: UUID, _ entryID: UUID) -> FilmTimes? { films[taskID]?.times }

    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        let times = files.first { $0.rank == 1 }?.times ?? []
        watched[taskID] = times.isEmpty ? nil : times
        // The others have their connections back, or give them up as they end.
        jobs.keys.forEach(pump)
    }

    // MARK: Reports

    private func totalReceived(_ job: Job) -> Int64 {
        job.plan.sizes.values.reduce(0, +) + job.received.values.reduce(0, +)
    }

    private func report(_ taskID: UUID, _ job: Job) {
        let parts = job.plan.tracks.flatMap(\.parts), done = parts.filter { job.plan.finished.contains($0.file) || job.plan.lost.contains($0.file) }
        let received = totalReceived(job)
        var expected: Int64?
        if done.count >= 3, !parts.isEmpty {
            // By how long they are: the last one is short.
            let got = done.reduce(0.0) { $0 + max(0.01, $1.seconds) }, all = parts.reduce(0.0) { $0 + max(0.01, $1.seconds) }
            let bytes = done.reduce(Int64(0)) { $0 + (job.plan.sizes[$1.file] ?? 0) }
            expected = max(received, received - bytes + Int64(Double(bytes) * all / got))
        }
        let phase = parts.isEmpty ? L("Reading the playlist") : L("Segment \(done.count)/\(parts.count)")
        host?.engine(taskID, progress: EngineProgress(receivedBytes: received, expectedBytes: expected, isEstimate: true, phase: phase))
    }

    private func save(_ taskID: UUID, _ job: Job, force: Bool = false) {
        guard force || Date().timeIntervalSince(job.lastSave) > 2 else { return }
        job.lastSave = Date()
        if let value = Self.encode(job.plan) { host?.engine(taskID, save: value) }
    }

    /// The single file the task ends as.
    private func rename(_ taskID: UUID, to name: String) {
        guard let task = store.task(taskID), task.entries.count == 1, let entry = task.entries.first, entry.name != name else { return }
        store.updateEntry(task: taskID, entry: entry.id) { $0.name = name }
    }

    static func outputName(task: DownloadTask, descriptor: TaskDescriptor) -> String {
        let raw = descriptor.name ?? task.entries.first?.name ?? task.title
        var base = (raw as NSString).deletingPathExtension
        let ext = (raw as NSString).pathExtension.lowercased()
        if !["m3u8", "m3u", "mpd", "ts", "mp4", ""].contains(ext) { base = raw }
        if base.isEmpty || ["index", "master", "playlist", "manifest", "prog_index", "chunklist"].contains(base.lowercased()) {
            base = task.source.originURL?.host ?? task.entries.first?.request.url.host ?? "video"
        }
        return FileNames.sanitize(base, fallback: "video") + ".mp4"
    }

    nonisolated static func looksLikeDASH(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(2048), as: UTF8.self)
        return head.contains("<MPD") || head.contains(":MPD")
    }
}

public enum StreamError: Error, LocalizedError, Equatable {
    case live
    case unsupportedKey(String)
    case badKey
    case needsTools(String)
    case nothing

    public var errorDescription: String? {
        switch self {
        case .live: return L("This is a live stream (its playlist has no end), which can't be downloaded yet")
        case .unsupportedKey(let method): return L("This encryption isn't supported (\(method)); streams with DRM aren't handled")
        case .badKey: return L("The decryption key has the wrong length")
        case .needsTools(let what): return L("Not possible on this platform: \(what)")
        case .nothing: return L("There is nothing to join")
        }
    }
}
