import Foundation

/// What joining a stream needs from the platform (plan section 11): AES-128 decryption, MPEG-TS to
/// MP4 without re-encoding, and putting a video and an audio track into one MP4. DMApple implements
/// it with CommonCrypto and AVFoundation; without it only unencrypted fragmented-MP4 streams with
/// one track can be joined.
public protocol StreamMediaTools: Sendable {
    func decryptAES128CBC(_ data: Data, key: Data, iv: Data) throws -> Data
    func remuxTransportStream(_ input: URL, to output: URL) async throws
    func merge(video: URL, audio: URL, to output: URL) async throws
}

/// `builtin/hls`: HLS playlists and DASH manifests (plan section 11). The playlists, keys and
/// segments are delegated transfers (a background URLSession on Apple platforms), so a stream keeps
/// downloading while the app is suspended; decrypting and joining the segments happens when the app
/// runs again. What the engine has learnt is saved with the task, so a restart picks up where it was.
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
        enum Stage: String, Codable { case manifests, parts, joining }
        var stage: Stage = .manifests
        /// Playlists and manifests to read: the first one, then a variant and its audio.
        var manifests: [Manifest] = []
        var tracks: [Track] = []
        var output: String
        var finished: Set<String> = []
        var sizes: [String: Int64] = [:]
    }

    struct Manifest: Codable, Equatable {
        var file: String
        var request: TaskRequest
        /// `main` (the link itself), `media` (a variant with its audio inside), `video`, `audio`.
        var role: String
        var read = false
    }

    struct Track: Codable, Equatable {
        var role: String
        /// `ts` or `mp4`.
        var container: String
        var parts: [Part]
    }

    struct Part: Codable, Equatable {
        var file: String
        var request: TaskRequest
        var key: String?
        var iv: Data?
    }

    private final class Job {
        var plan: Plan
        let folder: URL
        var inFlight: [UUID: String] = [:]
        var received: [String: Int64] = [:]
        var tries: [String: Int] = [:]
        var stopped = false
        var joining = false
        var lastSave = Date.distantPast
        init(plan: Plan, folder: URL) { self.plan = plan; self.folder = folder }
    }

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
        jobs[message.taskID].map { job in job.stopped = true }
        let request = message.descriptor.plainRequests.first ?? task.entries.first?.request
        var plan: Plan
        if let saved = message.savedState.flatMap({ try? Self.decode($0) }) {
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
        jobs[message.taskID] = job
        rename(message.taskID, to: job.plan.output)
        host?.engine(message.taskID, state: .running)
        // Playlists that arrived while the engine was away.
        for i in job.plan.manifests.indices where !job.plan.manifests[i].read && job.plan.finished.contains(job.plan.manifests[i].file) {
            guard read(message.taskID, job, manifest: i) else { return }
        }
        pump(message.taskID)
    }

    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID), let coordinator else { return }
        start(coordinator.startMessage(for: task))
    }

    public func pause(_ taskID: UUID) { halt(taskID, removing: false) }

    /// Stops the task and takes its record away, as the other engines do; the working folder goes
    /// always (it only holds parts), the finished file only when asked.
    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        halt(taskID, removing: true)
        guard let coordinator else { return }
        if let task = coordinator.store.task(taskID) {
            try? FileManager.default.removeItem(at: coordinator.folder(for: task).appendingPathComponent(Self.work))
            if deleteFiles, let root = coordinator.layout?.root(for: task) {
                for case let saved? in task.entries.map(\.savedPath) {
                    try? FileManager.default.removeItem(at: root.appendingPathComponent(saved))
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
            save(taskID, job, force: job.plan.manifests.contains { $0.file == file })
            report(taskID, job)
            pump(taskID)
        case .failed(let id, let file, let message):
            job.inFlight[id] = nil
            job.received[file] = nil
            let tries = (job.tries[file] ?? 0) + 1
            job.tries[file] = tries
            if tries >= attempts {
                let url = job.plan.tracks.flatMap(\.parts).first { $0.file == file }?.request.url
                    ?? job.plan.manifests.first { $0.file == file }?.request.url
                fail(taskID, L("Download failed (\(url?.lastPathComponent ?? file)): \(message)"))
            } else {
                pump(taskID)
            }
        }
    }

    // MARK: Work

    private func halt(_ taskID: UUID, removing: Bool) {
        guard let job = jobs[taskID] else { return }
        job.stopped = true
        for id in job.inFlight.keys { host?.engine(taskID, cancelTransfer: id) }
        job.inFlight = [:]
        if !removing { save(taskID, job, force: true) }
        jobs[taskID] = nil
    }

    private func fail(_ taskID: UUID, _ message: String) {
        guard let job = jobs[taskID] else { return }
        job.stopped = true
        for id in job.inFlight.keys { host?.engine(taskID, cancelTransfer: id) }
        save(taskID, job, force: true)
        jobs[taskID] = nil
        host?.engine(taskID, state: .failed(message))
    }

    /// Asks for the next playlists, keys and segments, or joins them when all are in.
    private func pump(_ taskID: UUID) {
        guard let job = jobs[taskID], !job.stopped, !job.joining else { return }
        let busy = Set(job.inFlight.values)
        switch job.plan.stage {
        case .manifests:
            for manifest in job.plan.manifests where !job.plan.finished.contains(manifest.file) && !busy.contains(manifest.file) {
                order(taskID, job, request: manifest.request, file: manifest.file)
            }
        case .parts:
            var free = concurrency - job.inFlight.count
            guard free > 0 else { return }
            // Keys first (small, and every segment after them needs one).
            let pending = job.plan.tracks.flatMap(\.parts).filter { !job.plan.finished.contains($0.file) && !busy.contains($0.file) }
            if pending.isEmpty, job.inFlight.isEmpty {
                join(taskID, job)
                return
            }
            for part in pending.sorted(by: { ($0.file.contains("/key-") ? 0 : 1) < ($1.file.contains("/key-") ? 0 : 1) }) {
                guard free > 0 else { break }
                order(taskID, job, request: part.request, file: part.file)
                free -= 1
            }
        case .joining:
            join(taskID, job)
        }
    }

    private func order(_ taskID: UUID, _ job: Job, request: TaskRequest, file: String) {
        do {
            let id = try host?.engine(taskID, transfer: TransferOrder(request: .request(request), file: file))
            if let id { job.inFlight[id] = file }
        } catch {
            fail(taskID, error.localizedDescription)
        }
    }

    /// A playlist or manifest arrived: work out what to fetch next. Returns false when the task failed.
    private func read(_ taskID: UUID, _ job: Job, manifest index: Int) -> Bool {
        let manifest = job.plan.manifests[index]
        job.plan.manifests[index].read = true
        let url = job.folder.appendingPathComponent(manifest.file)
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
                    var parts: [Part] = []
                    if let initialization = rep.initialization {
                        parts.append(Part(file: "\(Self.work)/\(role)/init", request: derived(manifest.request, initialization)))
                    }
                    for (i, segment) in rep.segments.enumerated() {
                        parts.append(Part(file: String(format: "%@/%@/%06d", Self.work, role, i), request: derived(manifest.request, segment)))
                    }
                    job.plan.tracks.append(Track(role: role, container: "mp4", parts: parts))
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
            fail(taskID, error.localizedDescription)
            return false
        }
        if job.plan.manifests.allSatisfy(\.read) {
            guard !job.plan.tracks.isEmpty else {
                fail(taskID, L("The stream has no segments to download"))
                return false
            }
            job.plan.stage = .parts
        }
        return true
    }

    private func track(_ media: HLSMedia, role: String, from request: TaskRequest) throws -> Track {
        var parts: [Part] = []
        var keys: [URL: String] = [:]
        var lastMap: HLSMap?
        for (i, segment) in media.segments.enumerated() {
            if let map = segment.map, map != lastMap {
                var r = derived(request, map.url)
                if let range = map.range { r.headers["Range"] = range.header }
                parts.append(Part(file: "\(Self.work)/\(role)/init-\(parts.count)", request: r))
                lastMap = map
            }
            var keyFile: String?
            var iv: Data?
            if let key = segment.key {
                guard key.method == "AES-128" else { throw StreamError.unsupportedKey(key.method) }
                guard let url = key.url else { throw StreamError.unsupportedKey(key.method) }
                if let file = keys[url] {
                    keyFile = file
                } else {
                    let file = "\(Self.work)/key-\(keys.count)"
                    keys[url] = file
                    keyFile = file
                    parts.append(Part(file: file, request: derived(request, url)))
                }
                iv = key.iv(sequence: segment.sequence)
            }
            var r = derived(request, segment.url)
            if let range = segment.range { r.headers["Range"] = range.header }
            parts.append(Part(file: String(format: "%@/%@/%06d", Self.work, role, i), request: r, key: keyFile, iv: iv))
        }
        return Track(role: role, container: media.isFragmentedMP4 ? "mp4" : "ts", parts: parts)
    }

    /// A request for a URL the stream named: the first request's headers and login, without its range.
    private func derived(_ request: TaskRequest, _ url: URL) -> TaskRequest {
        var headers = request.headers
        headers["Range"] = nil
        return TaskRequest(url: url, headers: headers, cookies: request.cookies)
    }

    // MARK: Joining

    private func join(_ taskID: UUID, _ job: Job) {
        guard !job.joining else { return }
        job.joining = true
        job.plan.stage = .joining
        save(taskID, job, force: true)
        host?.engine(taskID, progress: EngineProgress(receivedBytes: totalReceived(job), expectedBytes: totalReceived(job), phase: L("Joining")))
        let plan = job.plan
        let folder = job.folder
        let tools = tools
        Task { [weak self] in
            let result: Result<Int64, Error> = await Task.detached {
                do { return .success(try await Self.join(plan, folder: folder, tools: tools)) } catch { return .failure(error) }
            }.value
            self?.joined(taskID, job, result)
        }
    }

    private func joined(_ taskID: UUID, _ job: Job, _ result: Result<Int64, Error>) {
        guard jobs[taskID] === job, !job.stopped else { return }
        jobs[taskID] = nil
        switch result {
        case .success(let size):
            try? FileManager.default.removeItem(at: job.folder.appendingPathComponent(Self.work))
            host?.engine(taskID, files: [EngineFileInfo(path: job.plan.output, size: size, receivedBytes: size)])
            host?.engine(taskID, progress: EngineProgress(receivedBytes: size, expectedBytes: size))
            host?.engine(taskID, save: .null)
            host?.engine(taskID, state: .completed)
        case .failure(let error):
            // Keep the segments: joining can be tried again (resume the task).
            job.plan.stage = .parts
            host?.engine(taskID, save: Self.encode(job.plan) ?? .null)
            host?.engine(taskID, state: .failed(L("Couldn't join: \(error.localizedDescription)")))
        }
    }

    /// Decrypts and joins each track, then makes the one output file. Runs off the main actor.
    nonisolated static func join(_ plan: Plan, folder: URL, tools: StreamMediaTools?) async throws -> Int64 {
        let fm = FileManager.default
        let work = folder.appendingPathComponent(Self.work)
        var joined: [String: URL] = [:]
        for track in plan.tracks {
            let out = work.appendingPathComponent("\(track.role).\(track.container)")
            fm.createFile(atPath: out.path, contents: nil)
            let handle = try FileHandle(forWritingTo: out)
            defer { try? handle.close() }
            for part in track.parts where !part.file.contains("/key-") {
                var data = try Data(contentsOf: folder.appendingPathComponent(part.file))
                if let key = part.key {
                    guard let tools else { throw StreamError.needsTools(L("Decrypt")) }
                    let keyData = try Data(contentsOf: folder.appendingPathComponent(key))
                    guard keyData.count == 16 else { throw StreamError.badKey }
                    data = try tools.decryptAES128CBC(data, key: keyData, iv: part.iv ?? Data(count: 16))
                }
                try handle.write(contentsOf: data)
            }
            joined[track.role] = out
        }
        let output = folder.appendingPathComponent(plan.output)
        try? fm.removeItem(at: output)
        // One file per track in MP4 first.
        var mp4: [String: URL] = [:]
        for track in plan.tracks {
            guard let file = joined[track.role] else { continue }
            if track.container == "ts" {
                guard let tools else { throw StreamError.needsTools(L("Convert to MP4")) }
                let converted = work.appendingPathComponent("\(track.role).mp4")
                try await tools.remuxTransportStream(file, to: converted)
                mp4[track.role] = converted
            } else {
                mp4[track.role] = file
            }
        }
        if let video = mp4["video"], let audio = mp4["audio"] {
            guard let tools else { throw StreamError.needsTools(L("Merge video and audio")) }
            try await tools.merge(video: video, audio: audio, to: output)
        } else if let only = mp4["media"] ?? mp4["video"] ?? mp4["audio"] {
            try fm.moveItem(at: only, to: output)
        } else {
            throw StreamError.nothing
        }
        return (try fm.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
    }

    // MARK: Reports

    private func totalReceived(_ job: Job) -> Int64 {
        job.plan.sizes.values.reduce(0, +) + job.received.values.reduce(0, +)
    }

    private func report(_ taskID: UUID, _ job: Job) {
        let parts = job.plan.tracks.flatMap(\.parts).filter { !$0.file.contains("/key-") }
        let done = parts.filter { job.plan.finished.contains($0.file) }
        let received = totalReceived(job)
        var expected: Int64?
        if done.count >= 3, !parts.isEmpty {
            let average = done.reduce(Int64(0)) { $0 + (job.plan.sizes[$1.file] ?? 0) } / Int64(done.count)
            expected = max(received, average * Int64(parts.count))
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
