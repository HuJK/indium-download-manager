import Foundation

// Playing a file while it downloads (user decision 2026-12-24): the app tells engines which files somebody plays, and
// engines tell the app what of an unfinished file can be read already. An engine may ignore the first and keep quiet
// about the second: its files play once they are finished.

/// `priority`: a file that is wanted before the task's others.
public struct WantedFile: Hashable, Sendable {
    public var entry: UUID
    /// Inside the task's folder, as `files` reports have it.
    public var path: String
    /// 1: it plays now. 2: it plays after that one. 3: the user wants it before the others.
    public var rank: Int
    /// The bytes that are needed soon, the most urgent first; none of them twice. Always all of them: what is not
    /// here is not urgent any more. Where the size is unknown, they may go past the end.
    public var ranges: [Range<Int64>]
    /// The same in seconds, on the film's own clock, where it is played by time: what is not recorded or joined yet has
    /// no place in the file. Whoever plays it fills in what it knows, and leaves the other one empty.
    ///
    /// Both say what comes first and no more: the engine still has to get all of the file (`Parts`).
    public var times: [Range<Double>]

    public init(entry: UUID, path: String, rank: Int, ranges: [Range<Int64>] = [], times: [Range<Double>] = []) {
        self.entry = entry
        self.path = path
        self.rank = rank
        self.ranges = ranges
        self.times = times
    }

    /// As programs read it: `[{ path, rank, ranges: [[start, end], ...], times: [[start, end], ...] }]`.
    public static func json(_ files: [WantedFile]) -> JSONValue {
        func list(_ parts: [(Double, Double)]) -> JSONValue { .array(parts.map { .array([.number($0.0), .number($0.1)]) }) }
        return .array(files.map { file in
            .object(["path": .string(file.path), "rank": .number(Double(file.rank)),
                     "ranges": list(file.ranges.map { (Double($0.lowerBound), Double($0.upperBound)) }),
                     "times": list(file.times.map { ($0.lowerBound, $0.upperBound) })])
        })
    }

    /// What a player needs of a file, read at these places: the next of each, the end (it has the index of many films), and
    /// then more of each.
    static func ranges(at places: [Int64], size: Int64?, plays: Bool) -> [Range<Int64>] {
        inOrder(places.map { ($0, $0 + next) } + (size.map { $0 > 8 << 20 ? [($0 - 1 << 20, $0)] : [] } ?? [])
                + (plays ? places.map { ($0 + next, $0 + ahead) } : []), end: size)
    }

    /// The same by time, for a player that waits at these places.
    static func times(at places: [Double], end: Double?) -> [Range<Double>] {
        inOrder(places.map { ($0, $0 + 10) } + places.map { ($0 + 10, $0 + 60) }, end: end)
    }

    /// Each part once, where it is first.
    private static func inOrder<Place: Hashable & Sendable>(_ parts: [(Place, Place)], end: Place?) -> [Range<Place>] {
        var out: [Range<Place>] = [], known = Parts<Place>()
        for (from, to) in parts {
            let to = min(to, end ?? to)
            guard from < to else { continue }
            for part in known.missing(in: from..<to) {
                if let last = out.last, last.upperBound == part.lowerBound { out[out.count - 1] = last.lowerBound..<part.upperBound } else { out.append(part) }
            }
            known.add(from..<to)
        }
        return out
    }

    /// Needed at once. Engines hear about a reader again after so much.
    static let next: Int64 = 4 << 20
    /// Needed soon.
    private static let ahead: Int64 = 32 << 20
}

/// `film`: a file as whoever plays it needs it, in seconds, on its own clock. An engine that says nothing of it has files
/// that play as far as they are there.
public struct FilmTimes: Hashable, Sendable {
    /// What can be had of it. Of a broadcast that is how far one can look back, and it moves on.
    public var span: Range<Double>
    public var isLive: Bool
    /// What does not come any more, or never was there.
    public var lost: [Range<Double>]

    public init(span: Range<Double>, isLive: Bool = false, lost: [Range<Double>] = []) {
        self.span = span
        self.isLive = isLive
        self.lost = lost
    }

    /// As programs write it: `{ from, to, live, lost: [[from, to], ...] }`.
    public init?(_ value: JSONValue?) {
        guard let value, let to = value["to"]?.numberValue, to.isFinite else { return nil }
        let from = value["from"]?.numberValue ?? 0
        guard from < to else { return nil }
        self.init(span: from..<to, isLive: value["live"] == .bool(true), lost: (value["lost"]?.arrayValue ?? []).compactMap { part in
            guard let ends = part.arrayValue, ends.count == 2, let from = ends[0].numberValue, let to = ends[1].numberValue, from < to else { return nil }
            return from..<to
        })
    }
}

/// Where the file that plays is read.
struct ReadingPlace {
    enum State: Equatable {
        case read
        /// The reader had all it came for: another one goes on from there, or nobody does.
        case finished(Date)
        /// Nobody reads elsewhere yet.
        case left
    }
    let entry: UUID
    var reader: UUID
    /// What the engines were told begins here.
    var start: Int64
    var state = State.read

    func covers(_ offset: Int64) -> Bool { start <= offset && offset < start + WantedFile.next }

    var isOver: Bool {
        switch state {
        case .read: false
        case .finished(let when): Date().timeIntervalSince(when) > 10
        case .left: true
        }
    }
}

/// So many bytes of an unfinished file can be read from the place that was asked about.
public struct ReadablePart: Hashable, Sendable {
    public var file: URL
    public var bytes: Int64

    public init(file: URL, bytes: Int64) {
        self.file = file
        self.bytes = bytes
    }
}

/// Where a file comes from, for an engine whose server gives any part of it: what is not there yet is read from there.
public struct FileOrigin: Sendable {
    public var request: HTTPRequest
    public var transport: any HTTPTransport

    public init(request: HTTPRequest, transport: any HTTPTransport) {
        self.request = request
        self.transport = transport
    }

    init(_ request: TaskRequest, cookie: String?, policy: NetworkPolicy, transport: any HTTPTransport) {
        var headers = request.headers
        if let cookie { headers["Cookie"] = cookie }
        self.init(request: HTTPRequest(url: request.url, method: request.method, headers: headers.map { HTTPHeader($0.key, $0.value) }, body: request.body.map { Data($0.utf8) },
                                       policy: policy, connection: request.connection.isEmpty ? nil : request.connection), transport: transport)
    }

    /// Nil for a request that cannot be sent a second time.
    public static func of(_ request: TaskRequest, cookie: String?, policy: NetworkPolicy, transport: any HTTPTransport) -> FileOrigin? {
        guard request.method.uppercased() == "GET", !request.isBlob, ["http", "https"].contains(request.url.scheme?.lowercased() ?? "") else { return nil }
        return FileOrigin(request, cookie: cookie, policy: policy, transport: transport)
    }
}

/// Where to read a file of a task from, at one place in it.
public enum FileBytes: Sendable {
    /// On the disk: the rest of it (nil), or so many bytes from there on.
    case here(URL, Int64?)
    case from(FileOrigin)
    /// It has to come first.
    case notYet
    /// It does not come: paused or failed, or no such file any more.
    case stopped
}

extension TaskEntry {
    /// Inside its task's folder.
    public var innerPath: String { path.isEmpty ? name : path + "/" + name }
}

extension TaskCoordinator {
    /// What plays, and what plays next, in this order; empty: nothing any more. The first starts now, whatever waits
    /// or was paused; the second goes before the others that wait.
    public func want(_ files: [(task: UUID, entry: UUID)]) {
        var now: [UUID: [WantedFile]] = [:]
        reading.removeAll { $0.entry != files.first?.entry }
        if playedByTime?.entry != files.first?.entry { playedByTime = nil }
        for (index, file) in files.enumerated() {
            guard let entry = store.task(file.task)?.entries.first(where: { $0.id == file.entry }) else { continue }
            now[file.task, default: []].append(WantedFile(entry: entry.id, path: entry.innerPath, rank: index + 1, ranges: ranges(of: entry, in: file.task, rank: index + 1),
                                                              times: index == 0 ? playedByTime?.times ?? [] : []))
        }
        let changed = Set(wanted.keys).union(now.keys).filter { wanted[$0] != now[$0] }
        wanted = now
        if let first = files.first?.task, let task = store.task(first), !task.entries.allSatisfy({ $0.savedPath != nil }) { startNow(first) }
        changed.forEach(tellWanted)
        if maxConcurrent > 0 { pumpQueue() }
        for task in changed where store.subtasks(of: task).contains(where: \.isWaitingInQueue) { pumpSubtasks(of: task) }
    }

    private func ranges(of entry: TaskEntry, in taskID: UUID, rank: Int) -> [Range<Int64>] {
        // What it still becomes has no place in it: it is played by time.
        if isGrowing(entry.id, in: taskID) { return [] }
        let places = rank == 1 ? reading.map(\.start) : []
        return WantedFile.ranges(at: places.isEmpty ? [0] : places, size: entry.knownBytes, plays: rank == 1)
    }

    /// A reader of the file that plays is here. There are several at once (the index at the end, sound beside the picture).
    /// - Parameter waits: the bytes are not there yet. What nobody reads any more does not come before them.
    func reads(_ file: ArrivingFile, at offset: Int64, by reader: UUID, waits: Bool) {
        guard wanted[file.task]?.contains(where: { $0.entry == file.entry && $0.rank == 1 }) == true else { return }
        if waits { reading.removeAll { $0.state != .read && !$0.covers(offset) } }
        if let mine = reading.firstIndex(where: { $0.reader == reader }), !reading[mine].covers(offset) { reading.remove(at: mine) }
        if reading.contains(where: { $0.reader == reader }) {
            guard waits else { return }
        } else if let known = reading.firstIndex(where: { $0.covers(offset) }) {
            if reading[known].state == .read {
                reading.insert(ReadingPlace(entry: file.entry, reader: reader, start: reading[known].start), at: known + 1)
            } else {
                (reading[known].reader, reading[known].state) = (reader, .read)
            }
        } else {
            reading.removeAll(where: \.isOver)
            reading.insert(ReadingPlace(entry: file.entry, reader: reader, start: offset), at: 0)
            reading = Array(reading.prefix(4))
        }
        tellPlaces(of: file)
    }

    /// - Parameter finished: it has read what it came for; else its bytes are not wanted any more.
    func stopsReading(_ file: ArrivingFile, by reader: UUID, finished: Bool) {
        guard let mine = reading.firstIndex(where: { $0.reader == reader }) else { return }
        if finished {
            reading[mine].state = .finished(Date())
        } else if reading.contains(where: { $0.reader != reader && $0.state == .read }) {
            reading.remove(at: mine)
            tellPlaces(of: file)
        } else {
            // The next one tells where it goes on.
            reading[mine].state = .left
        }
    }

    /// Whoever plays the file by time waits at these places of the film, the newest first. The last ones count until there
    /// are others.
    func waits(_ file: ArrivingFile, at places: [Double]) {
        guard let index = wanted[file.task]?.firstIndex(where: { $0.entry == file.entry && $0.rank == 1 }), !places.isEmpty else { return }
        let times = WantedFile.times(at: places, end: film(file.entry, in: file.task).flatMap { $0.isLive ? nil : $0.span.upperBound })
        playedByTime = (file.entry, times)
        guard wanted[file.task]![index].times != times || !wanted[file.task]![index].ranges.isEmpty else { return }
        (wanted[file.task]![index].ranges, wanted[file.task]![index].times) = ([], times)
        tellWanted(file.task)
    }

    /// The file in seconds, as its engine says.
    func film(_ entryID: UUID, in taskID: UUID) -> FilmTimes? {
        guard let task = store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }) else { return nil }
        return fetchers(of: entry, in: task).lazy.compactMap { [self] in engine(for: $0.engine)?.film($0.id, $1.id) ?? films[$0.id]?[$1.innerPath] }.first
    }

    /// The task itself, and its subtasks that fetch this file.
    private func fetchers(of entry: TaskEntry, in task: DownloadTask) -> [(DownloadTask, TaskEntry)] {
        [(task, entry)] + store.subtasks(of: task.id).compactMap { child in Self.fetched(entry.id, of: task, by: child).map { (child, $0) } }
    }

    private func tellPlaces(of file: ArrivingFile) {
        guard let index = wanted[file.task]?.firstIndex(where: { $0.entry == file.entry && $0.rank == 1 }),
              let entry = store.task(file.task)?.entries.first(where: { $0.id == file.entry }) else { return }
        let ranges = ranges(of: entry, in: file.task, rank: 1)
        guard ranges != wanted[file.task]?[index].ranges else { return }
        wanted[file.task]?[index].ranges = ranges
        tellWanted(file.task)
    }

    /// What somebody plays, and then what the user wants first.
    func wantedFiles(of task: DownloadTask) -> [WantedFile] {
        let played = wanted[task.id] ?? []
        return played + (task.filesFirst ?? []).compactMap { id in
            guard !played.contains(where: { $0.entry == id }), let entry = task.entries.first(where: { $0.id == id }), entry.savedPath == nil else { return nil }
            return WantedFile(entry: id, path: entry.innerPath, rank: 3)
        }
    }

    /// Tells a task's engine, and those of the subtasks that fetch the files for it.
    func tellWanted(_ taskID: UUID) {
        guard let task = store.task(taskID) else { return }
        let files = wantedFiles(of: task)
        engine(for: task.engine)?.priority(taskID, files)
        for child in store.subtasks(of: taskID) {
            engine(for: child.engine)?.priority(child.id, files.compactMap { file in
                Self.fetched(file.entry, of: task, by: child).map { WantedFile(entry: $0.id, path: $0.innerPath, rank: file.rank, ranges: file.ranges, times: file.times) }
            })
        }
    }

    /// The file a subtask fetches as this one of its task.
    static func fetched(_ entryID: UUID, of task: DownloadTask, by child: DownloadTask) -> TaskEntry? {
        guard let entry = task.entries.first(where: { $0.id == entryID }) else { return nil }
        if let known = child.subtask?.entry { return known == entryID && child.entries.count == 1 ? child.entries[0] : nil }
        let place = child.directory.map { $0.isEmpty ? "" : $0 + "/" } ?? ""
        return child.entries.first { place + $0.innerPath == entry.innerPath }
    }

    /// Where the player gets a file's bytes at one place.
    /// - Parameter patient: waits for a download that is nearly there, rather than ask the server for the same bytes.
    public func bytes(of entryID: UUID, in taskID: UUID, at offset: Int64, patient: Bool = true) -> FileBytes {
        guard let task = store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }) else { return .stopped }
        if let saved = entry.savedPath, let layout {
            let file = layout.root(for: task).appendingPathComponent(saved)
            return FileManager.default.fileExists(atPath: file.path) ? .here(file, nil) : .stopped
        }
        let going = [.queued, .downloading, .seeding, .completed, .needsForeground].contains(entry.state)
        for (owner, entry) in fetchers(of: entry, in: task) {
            guard let engine = engine(for: owner.engine) else { continue }
            if let saved = entry.savedPath, let layout { return .here(layout.root(for: owner).appendingPathComponent(saved), nil) }
            if let part = engine.readable(owner.id, entry.id, from: offset), part.bytes > 0 { return .here(part.file, part.bytes) }
            if let origin = engine.origin(owner.id, entry.id) {
                // Nearly there: waiting for it is quicker than asking again.
                let near = offset - (engine.readable(owner.id, entry.id, from: 0)?.bytes ?? .min / 2)
                return patient && going && near >= 0 && near < 1 << 20 ? .notYet : .from(origin)
            }
        }
        if let ready = readyParts[taskID]?[entry.innerPath]?.first(where: { $0.contains(offset) }) {
            return .here(folder(for: task).appendingPathComponent(entry.innerPath), ready.upperBound - offset)
        }
        if let request = origins[taskID]?[entry.innerPath], let originTransport, let origin = FileOrigin.of(request, cookie: nil, policy: task.policy, transport: originTransport) {
            return .from(origin)
        }
        return going ? .notYet : .stopped
    }

    /// Something of the file is here, and nobody knows how long it becomes.
    func isGrowing(_ entryID: UUID, in taskID: UUID) -> Bool {
        guard let task = store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }), entry.savedPath == nil, entry.knownBytes == nil else { return false }
        if case .here = bytes(of: entryID, in: taskID, at: 0) { return true }
        return false
    }

    /// Whether a file can be played before it is finished, as far as the app knows.
    public func playsUnfinished(_ entryID: UUID, in taskID: UUID) -> Bool {
        guard let task = store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }), entry.savedPath == nil else { return false }
        if readyParts[taskID]?[entry.innerPath] != nil || origins[taskID]?[entry.innerPath] != nil && originTransport != nil { return true }
        return fetchers(of: entry, in: task).contains { engine(for: $0.0.engine)?.playsUnfinished == true }
    }

    /// Without waiting for a slot: another task gives its own up, and goes on when there is one again.
    private func startNow(_ id: UUID) {
        guard let task = store.task(id) else { return }
        let isRunning = !task.isWaitingInQueue && [.queued, .downloading, .seeding].contains(task.state)
        guard !isRunning, task.state != .needsUser || task.isWaitingInQueue else { return }
        if maxConcurrent > 0, runningCount >= maxConcurrent,
           let other = store.tasks.first(where: { $0.id != id && !$0.isWaitingInQueue && [.queued, .downloading].contains($0.state) && wanted[$0.id] == nil }) {
            pause(other.id)
            store.update(other.id) { task in
                task.queuedAt = Date(timeIntervalSince1970: 0)
                for i in task.entries.indices where [.paused, .downloading].contains(task.entries[i].state) { task.entries[i].state = .queued }
            }
        }
        resume(id)
    }
}
