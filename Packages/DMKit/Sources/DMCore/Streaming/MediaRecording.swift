import Foundation

/// The MP4 a film becomes that comes in segments: a page's media source (MSE), a stream (HLS, DASH). While it is fed, the file is a fragmented MP4
/// that only grows, so it can be played already; in the end it gets its index and is an ordinary MP4, with every byte
/// where it was: whoever plays it reads on. Nothing is encoded again, and what was recorded survives the app's end.
public final class RecordedFile: @unchecked Sendable {
    /// How the page's source buffer was set when it got the bytes.
    public struct Placement: Hashable, Sendable {
        /// `timestampOffset`, `appendWindowStart` and `appendWindowEnd` (nil: no end), in seconds.
        public var offset: Double
        public var start: Double
        public var end: Double?
        /// `mode === "sequence"`: the media follows what came before, whatever its own times say.
        public var sequence: Bool
        /// What its head says about when a track begins counts (`edts`).
        public var edits: Bool

        public init(offset: Double = 0, start: Double = 0, end: Double? = nil, sequence: Bool = false, edits: Bool = false) {
            self.offset = offset
            self.start = start
            self.end = end
            self.sequence = sequence
            self.edits = edits
        }
    }

    public struct Contents: Hashable, Sendable {
        /// What of the file can be read.
        public var bytes: Int64 = 0
        /// Media it has got, in seconds.
        public var seconds = 0.0
        public var hasVideo = false
    }

    public enum Failure: Error, Equatable, LocalizedError {
        case protected
        case unsupported(String)
        case nothing

        public var errorDescription: String? {
            switch self {
            case .protected: return L("This video is protected by DRM; a recording of it can't be played")
            case .unsupported(let type): return L("The formats this page uses can't be saved as MP4: \(type)")
            case .nothing: return L("Nothing has been recorded yet")
            }
        }
    }

    /// Media that waits for the other buffers' first words: the file's head names every track.
    private static let patience = 10.0

    public let url: URL
    private let queue = DispatchQueue(label: "indium.recorded-file")
    private let onFailure: @Sendable (any Error) -> Void
    private let lock = NSLock()
    private var known = Contents()
    // On `queue`.
    private var feeds: [Int: Feed] = [:]
    private var tracks: [WrittenTrack] = []
    private var held: [(track: Int, frames: [RecordedTrack.Frame], data: Data)] = []
    private var file: FileHandle?
    private var pieces: UInt32 = 0
    /// The tracks as the file's last head has them.
    private var described: [Init] = []
    /// How long the page says it becomes, in thousandths of a second (0: nobody knows), and where the file's heads say so.
    private var length: UInt64 = 0
    private var lengths: [UInt64] = []
    /// What the page feeds is nothing for an MP4.
    private var problem: Failure?
    private var stopped = false
    private var kept = ""

    /// `onFailure` hears once that the disk refused (full, usually); nothing is written after that.
    public init(_ url: URL, onFailure: @escaping @Sendable (any Error) -> Void = { _ in }) {
        self.url = url
        self.onFailure = onFailure
    }

    /// One that is finished already.
    public convenience init(_ url: URL, finished: Contents) {
        self.init(url)
        (known, stopped) = (finished, true)
    }

    public var contents: Contents { lock.withLock { known } }

    /// A source buffer the page added. `takes`: only its picture (true) or its sound (false).
    public func open(buffer: Int, type: String, takes isVideo: Bool? = nil) {
        queue.async { self.feeds[buffer] = self.feeds[buffer] ?? Feed(type: type, isVideo: isVideo) }
    }

    /// After its buffers are open, before anything else: goes on with the file as it was left, also when the app was ended
    /// over it. What came whole of it stays, its tracks keep their numbers and clocks, and none of it is written twice.
    public func goOn() async throws {
        try await onQueue { file in
            guard file.file == nil, FileManager.default.fileExists(atPath: file.url.path) else { return }
            let handle = try FileHandle(forUpdating: file.url), length = try handle.seekToEnd()
            var at = UInt64(Self.beginning.count), whole = at, pieces: UInt32 = 0, inits: [Init] = []
            while at + 8 <= length {
                try handle.seek(toOffset: at)
                let head = Bytes(try handle.read(upToCount: 8) ?? Data()), size = UInt64(head.u32(0)), name = head.name(4)
                guard size >= 8, size <= length - at else { break }
                if name == "moov" {
                    try handle.seek(toOffset: at)
                    let moov = Bytes(try handle.read(upToCount: Int(size)) ?? Data())
                    // Not the index of a file that was finished.
                    if moov.find(["mvex"], in: 8..<moov.count) != nil { inits = try Init.read(moov).values.sorted { $0.id < $1.id } }
                }
                at += size
                if name == "moof" { pieces += 1 } else { whole = at }
            }
            guard !inits.isEmpty else { return try handle.close() }
            try handle.truncate(atOffset: whole)
            try handle.seekToEnd()
            let had = try RecordedTrack.read(file.url)
            (file.file, file.pieces) = (handle, pieces)
            file.tracks = inits.map { info in
                let buffer = file.feeds.keys.sorted().first { file.feeds[$0]!.isVideo.map { $0 == info.isVideo } ?? true } ?? 0
                return WrittenTrack(buffer: buffer, info: info, goesOn: had.first { $0.key == info.key })
            }
            file.described = file.tracks.map(\.info)
            file.lock.withLock { file.known = Contents(bytes: Int64(whole), seconds: file.tracks.map(\.seconds).max() ?? 0, hasVideo: inits.contains(where: \.isVideo)) }
        }
    }

    /// A segment that is here whole, in one file or several (what it needs to be read, then itself). It is in the film
    /// after this. `offset`: from the segment's clock to the film's.
    public func add(_ segment: [URL], buffer: Int, offset: Double) async throws {
        try await onQueue { file in
            guard file.feeds[buffer] != nil else { return }
            // A beginning before 0 is kept: it is moved in the end.
            let placement = Placement(offset: offset, start: -3600, edits: true)
            for part in segment {
                let handle = try FileHandle(forReadingFrom: part)
                defer { try? handle.close() }
                while let data = try handle.read(upToCount: 1 << 22), !data.isEmpty {
                    file.feeds[buffer]!.take(data, placement)
                    try file.read(buffer)
                }
            }
            try file.giveUp(buffer)
        }
    }

    private func onQueue(_ work: @escaping @Sendable (RecordedFile) throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard !stopped else { return done.resume(throwing: CancellationError()) }
                done.resume(with: Result { try work(self) })
            }
        }
    }

    /// How long it becomes, as the page says; whoever plays it on the way can show that.
    public func lasts(_ seconds: Double) {
        write { file in
            let length = seconds.isFinite && seconds > 0 ? UInt64(min(seconds, 1e9) * 1000) : 0
            guard length != file.length else { return }
            file.length = length
            guard let handle = file.file else { return }
            for place in file.lengths {
                try handle.seek(toOffset: place)
                try handle.write(contentsOf: Self.number(length))
            }
            try handle.seekToEnd()
        }
    }

    /// Only this part is wanted (seconds; `to` nil: to the end): the finished file has no more than that.
    public func keep(from: Double, to: Double?) {
        write { file in
            let text = "\(from) \(to ?? .infinity)"
            guard text != file.kept, from > 0 || to != nil else { return }
            try FileManager.default.createDirectory(at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: Self.note(file.url), options: .atomic)
            file.kept = text
        }
    }

    private static func number(_ value: UInt64) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    public func append(_ data: Data, buffer: Int, placement: Placement = Placement()) {
        write { file in
            guard file.feeds[buffer] != nil else { return }
            file.feeds[buffer]!.take(data, placement)
            try file.read(buffer)
        }
    }

    /// `abort()`: a segment that is not complete yet is given up, but for its frames that came whole.
    public func reset(buffer: Int) { write { try $0.giveUp(buffer) } }

    /// Nothing is taken any more, and everything is in the file.
    public func close() async {
        await withCheckedContinuation { done in
            queue.async { [self] in
                if !stopped {
                    do {
                        for buffer in feeds.keys.sorted() { try giveUp(buffer) }
                        try flush()
                    } catch { onFailure(error) }
                }
                stopped = true
                try? file?.close()
                file = nil
                done.resume()
            }
        }
    }

    /// Closes the file and gives it its index. Without a frame in it there is no file.
    @discardableResult
    public func finish() async throws -> Contents {
        await close()
        let problem = queue.sync { self.problem }
        guard contents.bytes > 0 else { throw problem ?? .nothing }
        let url = url
        let done = try await Task.detached { try Self.finish(url) }.value
        lock.withLock { known = done }
        return done
    }

    // MARK: What the page feeds

    private func write(_ work: @escaping @Sendable (RecordedFile) throws -> Void) {
        queue.async { [self] in
            guard !stopped, problem == nil else { return }
            do { try work(self) } catch let failure as Failure { problem = failure } catch {
                stopped = true
                onFailure(error)
            }
        }
    }

    private func giveUp(_ buffer: Int) throws {
        guard let fragments = feeds[buffer]?.waiting else {
            feeds[buffer]?.restart()
            return
        }
        try take(fragments, buffer)
        feeds[buffer]?.restart()
    }

    /// Reads the boxes that came whole.
    private func read(_ buffer: Int) throws {
        while true {
            if let fragments = feeds[buffer]!.waiting {
                guard feeds[buffer]!.received >= feeds[buffer]!.needed else { return }
                try take(fragments, buffer)
                feeds[buffer]!.waiting = nil
            }
            guard let (name, bytes, at) = feeds[buffer]!.next() else {
                if feeds[buffer]!.isUnreadable, !feeds[buffer]!.sawBox { throw Failure.unsupported(feeds[buffer]!.type) }
                return
            }
            switch name {
            case "moov":
                let only = feeds[buffer]!.isVideo, all = try Init.read(Bytes(bytes)), found = all.filter { only == nil || $0.value.isVideo == only }
                // What waits was made with the words before.
                if tracks.contains(where: { track in track.buffer == buffer && found.values.contains { $0.key == track.info.key && !$0.isLike(track.info) } }) { try flush() }
                (feeds[buffer]!.tracks, feeds[buffer]!.all) = (found, all)
                for info in found.values.sorted(by: { $0.key < $1.key }) { describe(info, buffer) }
                if !held.isEmpty { try flushIfComplete() }
            case "moof":
                let known = feeds[buffer]!.tracks, fragments = try Fragment.read(Bytes(bytes), at: at, inits: feeds[buffer]!.all).filter { known[$0.track.id] != nil }
                feeds[buffer]!.wait(for: fragments, at: at)
            default: break
            }
        }
    }

    private func describe(_ info: Init, _ buffer: Int) {
        if let i = tracks.firstIndex(where: { $0.buffer == buffer && $0.info.key == info.key }) {
            if !tracks[i].info.isLike(info) { tracks[i].info = info }
        } else {
            tracks.append(WrittenTrack(buffer: buffer, info: info))
        }
    }

    private func take(_ fragments: [Fragment], _ buffer: Int) throws {
        for fragment in fragments {
            guard let i = tracks.firstIndex(where: { $0.buffer == buffer && $0.info.key == fragment.track.key }), let feed = feeds[buffer] else { continue }
            let frames = tracks[i].placed(fragment, feed.placement, limit: feed.received)
            guard let first = frames.map(\.pts).min(), let last = frames.map({ $0.pts + $0.duration }).max(), tracks[i].isNew(first..<max(first + 1, last)) else { continue }
            tracks[i].end = max(tracks[i].end ?? last, last)
            tracks[i].length += frames.reduce(0) { $0 + $1.duration }
            // The frames, one after another.
            var data = Data(capacity: frames.reduce(0) { $0 + $1.size }), moved = frames
            for j in moved.indices {
                moved[j].at = UInt64(data.count)
                data.append(feed.bytes(frames[j].at, frames[j].size))
            }
            held.append((i, moved, data))
        }
        try flushIfComplete()
    }

    private func flushIfComplete() throws {
        let isComplete = !described.isEmpty || feeds.values.allSatisfy { !$0.tracks.isEmpty }
        if isComplete || tracks.contains(where: { $0.seconds > Self.patience }) { try flush() }
    }

    // MARK: Writing

    private func flush() throws {
        for (track, frames, data) in held {
            var out = Data()
            if file == nil {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: url.path, contents: nil)
                file = try FileHandle(forWritingTo: url)
                out = Self.beginning
            }
            // Another quality, or a track that came later: the head once more, as it is from here on.
            if tracks.map(\.info) != described {
                described = tracks.map(\.info)
                let head = head(), at = UInt64(contents.bytes) + UInt64(out.count)
                out.append(head)
                if let place = Bytes(head).find(["mvex", "mehd"], in: 8..<head.count) { lengths.append(at + UInt64(place.lowerBound) + 4) }
            }
            for run in Self.runs(frames) { piece(Array(frames[run]), of: track, data, to: &out) }
            do {
                try file!.write(contentsOf: out)
                // What it was made from goes next.
                try file!.settle()
            } catch {
                // Nobody knows how much of it is there: it ends with what is, and can go on from that.
                try? file!.truncate(atOffset: UInt64(contents.bytes))
                throw error
            }
            lock.withLock {
                known.bytes += Int64(out.count)
                known.seconds = tracks.map(\.seconds).max() ?? 0
                known.hasVideo = tracks.contains { $0.info.isVideo }
            }
        }
        held = []
    }

    /// What follows its place becomes the `mdat` of the ordinary MP4.
    static let beginning: Data = {
        var data = Box("ftyp") { $0.text("isom"); $0.u32(0x200); $0.text("isomiso5avc1mp41") }.data
        data.box("free") { $0.u64(0) }
        return data
    }()
    static let mediaAt = UInt64(beginning.count - 16)

    private func head() -> Data {
        Box("moov") { moov in
            moov.movieHeader(length: 0, tracks: tracks.count)
            for (i, track) in tracks.enumerated() {
                moov.track(UInt32(i + 1), track.look, length: 0, shown: 0) { stbl in
                    stbl.box("stsd") { out in out.u32(0); out.u32(UInt32(track.info.entries.count)); track.info.entries.forEach { out.append($0) } }
                    for name in ["stts", "stsc", "stco"] { stbl.box(name) { $0.u64(0) } }
                    stbl.box("stsz") { $0.u32(0); $0.u64(0) }
                }
            }
            moov.box("mvex") { mvex in
                mvex.box("mehd") { $0.u32(0x100_0000); $0.u64(length) }
                for i in tracks.indices { mvex.box("trex") { $0.u32(0); $0.u32(UInt32(i + 1)); $0.u32(1); $0.u32(0); $0.u32(0); $0.u32(0) } }
            }
        }.data
    }

    /// Frames that follow each other without a hole and have one description.
    private static func runs(_ frames: [RecordedTrack.Frame]) -> [Range<Int>] {
        var out: [Range<Int>] = [], from = 0
        for i in 1...frames.count where i == frames.count || frames[i].dts != frames[i - 1].dts + frames[i - 1].duration || frames[i].description != frames[from].description {
            out.append(from..<i)
            from = i
        }
        return out
    }

    private func piece(_ frames: [RecordedTrack.Frame], of track: Int, _ data: Data, to out: inout Data) {
        // A time before 0 cannot be written: such a frame is decoded a little later, and shown when it should be.
        let dts = frames.enumerated().map { max($1.dts, Int64($0)) }
        pieces += 1
        func moof(_ size: Int) -> Data {
            Box("moof") { moof in
                moof.box("mfhd") { $0.u32(0); $0.u32(pieces) }
                moof.box("traf") { traf in
                    traf.box("tfhd") { $0.u32(0x2_0002); $0.u32(UInt32(track + 1)); $0.u32(UInt32(frames[0].description + 1)) }
                    traf.box("tfdt") { $0.u32(0x100_0000); $0.u64(UInt64(dts[0])) }
                    traf.box("trun") {
                        $0.u32(0x100_0f01); $0.u32(UInt32(frames.count)); $0.u32(UInt32(size + 8))
                        for (i, frame) in frames.enumerated() {
                            $0.u32(UInt32(clamping: i + 1 < frames.count ? dts[i + 1] - dts[i] : frame.dts + frame.duration - dts[i]))
                            $0.u32(UInt32(frame.size))
                            $0.u32(frame.sync ? 0x200_0000 : 0x101_0000)
                            $0.u32(UInt32(bitPattern: Int32(clamping: frame.pts - dts[i])))
                        }
                    }
                }
            }.data
        }
        let from = Int(frames[0].at), size = frames.reduce(0) { $0 + $1.size }
        out.append(moof(moof(0).count))
        out.box("mdat") { $0.append(data[(data.startIndex + from)..<(data.startIndex + from + size)]) }
    }
}

/// A source buffer's bytes on their way: only what is still to be read is kept.
private struct Feed {
    let type: String
    var tracks: [UInt32: Init] = [:]
    /// With those that are not taken.
    var all: [UInt32: Init] = [:]
    /// Of a `moof`: its frames are taken once the last of them came.
    var waiting: [Fragment]?
    private(set) var needed: UInt64 = 0
    private(set) var received: UInt64 = 0
    /// How the buffer was set when the waiting `moof` began.
    private(set) var placement = RecordedFile.Placement()
    private(set) var isUnreadable = false
    private(set) var sawBox = false
    private var pending = Data()
    /// Where the next box begins, in all that was fed.
    private var at: UInt64 = 0
    private var placements: [(from: UInt64, placement: RecordedFile.Placement)] = []

    /// Only its picture, or only its sound; nil: both.
    let isVideo: Bool?

    init(type: String, isVideo: Bool?) { (self.type, self.isVideo) = (type, isVideo) }

    private var start: UInt64 { received - UInt64(pending.count) }

    mutating func take(_ data: Data, _ placement: RecordedFile.Placement) {
        guard !isUnreadable else { return }
        if placements.last?.placement != placement { placements.append((received, placement)) }
        pending.append(data)
        received += UInt64(data.count)
        drop()
    }

    /// Segments may be cut anywhere; after this a new one begins.
    mutating func restart() {
        (waiting, isUnreadable) = (nil, false)
        (pending, placements, at) = (Data(), [], received)
    }

    /// What is read, or belongs to a box nobody needs, goes.
    private mutating func drop() {
        guard waiting == nil, at > start else { return }
        pending = Data(pending.dropFirst(Int(min(at - start, UInt64(pending.count)))))
        while placements.count > 1, placements[1].from <= at { placements.removeFirst() }
    }

    mutating func wait(for fragments: [Fragment], at moof: UInt64) {
        waiting = fragments
        needed = fragments.flatMap(\.samples).map { $0.at + UInt64($0.size) }.max() ?? moof
        placement = placements.last { $0.from <= moof }?.placement ?? .init()
    }

    func bytes(_ at: UInt64, _ size: Int) -> Data {
        guard at >= start, at + UInt64(size) <= received else { return Data(count: size) }
        let from = pending.startIndex + Int(at - start)
        return pending[from..<(from + size)]
    }

    /// The next box: a `moov` or a `moof` whole, of the others the name.
    mutating func next() -> (name: String, bytes: Data, at: UInt64)? {
        drop()
        guard !isUnreadable, at >= start, received >= at + 8 else { return nil }
        let head = Bytes(bytes(at, Int(min(16, received - at)))), name = head.name(4)
        var size = UInt64(head.u32(0)), least: UInt64 = 8
        if size == 1 {
            guard head.count == 16 else { return nil }
            (size, least) = (head.u64(8), 16)
        }
        guard size >= least, name.allSatisfy(\.isASCII) else { isUnreadable = true; return nil }
        sawBox = sawBox || ["moov", "moof", "ftyp", "styp", "sidx", "mdat", "free", "emsg", "prft", "uuid"].contains(name)
        guard name == "moov" || name == "moof" else {
            defer { at += size }
            return (name, Data(), at)
        }
        guard size <= 64 << 20 else { isUnreadable = true; return nil }
        guard received >= at + size else { return nil }
        defer { at += size }
        return (name, bytes(at, Int(size)), at)
    }
}

/// A track on its way into the file.
private struct WrittenTrack {
    let buffer: Int
    var info: Init
    let timescale: Int64
    /// Where what it has ends.
    var end: Int64?
    var length: Int64 = 0
    /// What came of each quality.
    private var had: [(info: Init, parts: Parts<Int64>)] = []

    /// Of a file that is gone on with: what it had before.
    private var before = Parts<Int64>()

    init(buffer: Int, info: Init, goesOn track: RecordedTrack?) {
        (self.buffer, self.info, timescale) = (buffer, info, info.timescale)
        guard let track else { return }
        (end, length) = (track.end, track.length)
        track.spans().forEach { before.add($0) }
    }

    init(buffer: Int, info: Init) {
        self.buffer = buffer
        self.info = info
        // A coarse clock would round other qualities' times too much.
        timescale = info.timescale >= 10_000 ? info.timescale : info.timescale * (10_000 / info.timescale + 1)
    }

    var seconds: Double { Double(length) / Double(timescale) }

    /// A page that went elsewhere and came back loads some of it again: the same quality is not written twice.
    mutating func isNew(_ part: Range<Int64>) -> Bool {
        let own = had.firstIndex { $0.info == info } ?? had.count
        if own == had.count { had.append((info, Parts())) }
        // What is left over by rounding is nothing new; but a piece may be a single short frame.
        let slack = min(max(1, timescale / 50), Int64(part.count) / 2)
        guard before.missing(in: part).contains(where: { $0.upperBound - $0.lowerBound > slack }) else { return false }
        guard had[own].parts.missing(in: part).contains(where: { $0.upperBound - $0.lowerBound > slack }) else { return false }
        had[own].parts.add(part)
        return true
    }

    var look: TrackLook { TrackLook(isVideo: info.isVideo, timescale: timescale, language: info.language, matrix: info.matrix, width: info.width, height: info.height) }

    /// A fragment's frames on this track's clock: moved by the buffer's offset, cut at its window.
    func placed(_ fragment: Fragment, _ placement: RecordedFile.Placement, limit: UInt64) -> [RecordedTrack.Frame] {
        let scale = Double(timescale) / Double(fragment.track.timescale)
        let exact = timescale % fragment.track.timescale == 0 ? timescale / fragment.track.timescale : nil
        func ticks(_ value: Int64) -> Int64 { exact.map { value * $0 } ?? Int64((Double(value) * scale).rounded()) }
        var shift = Int64((placement.offset * Double(timescale)).rounded()) - (placement.edits ? ticks(fragment.track.edit) : 0)
        if placement.sequence, let first = fragment.samples.map({ $0.dts + $0.cts }).min() { shift = (end ?? shift) - ticks(first) }
        let from = Int64((placement.start * Double(timescale)).rounded())
        let to = placement.end.map { $0 * Double(timescale) }.flatMap { $0 < Double(Int64.max / 4) ? Int64($0.rounded()) : nil }
        var out: [RecordedTrack.Frame] = [], waiting = false
        for sample in fragment.samples {
            let dts = ticks(sample.dts), pts = ticks(sample.dts + sample.cts)
            let frame = RecordedTrack.Frame(dts: dts + shift, pts: pts + shift, duration: max(1, ticks(sample.dts + sample.duration) - dts),
                                            at: sample.at, size: sample.size, sync: sample.sync, description: sample.description)
            // Outside the window, or its bytes never came: gone, and so is what builds on it.
            guard frame.pts >= from, to.map({ frame.pts + frame.duration <= $0 + 1 }) ?? true, sample.at + UInt64(sample.size) <= limit else { waiting = true; continue }
            if waiting, !frame.sync { continue }
            waiting = false
            out.append(frame)
        }
        return out
    }
}
