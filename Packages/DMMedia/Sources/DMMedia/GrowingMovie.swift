#if canImport(AVFoundation)
import AVFoundation
#endif
import DMCore
import Foundation

/// What the player plays from an address of this app's.
public protocol PlayedStream: Actor {
    func open() async throws -> URL
    func stop()
}

extension MediaStream: PlayedStream {}

/// A fragmented MP4 that still grows, whoever writes it: nobody has to know how long it becomes. The player gets its
/// segments as they are, in a playlist (HLS), in the order of their time.
///
/// Where its engine or the file itself says how long it will be, it is listed to its end at once, as any film is. What is
/// not there yet, at the end or in the middle, is a guess, by time: it is waited for when the player asks, and the engine
/// hears that it is (`FilmTimes`, `WantedFile.times`). Where the file turns out otherwise (`isStuck`), it has to be opened
/// again. Holes that stay are closed up. Of another file nobody knows the end, so its playlist grows, and the system's
/// player shows it as a broadcast.
public actor GrowingMovie: PlayedStream {
    /// The file is no fragmented MP4.
    public struct Unsuitable: Error {}

    /// A segment, by the time of the track that leads its list.
    private struct Bit {
        var segment: GrowingFragments.Segment
        var head: Int
        var start: Double
        var end: Double
        var isSync: Bool
    }

    private struct Piece {
        var segments: [GrowingFragments.Segment]
        var head: Int
        var back: Double
        var length: Double
    }

    /// Listed before it is there: from when to when, and with which head. A hole is several of them. The film's own parts
    /// begin a little beside where they were expected: `slack` away at most.
    private struct Plan {
        var part: Range<Double>
        var slack: Double
        var isFirst: Bool
        var isLast: Bool
        var head: Int
    }

    private enum Item { case made(Piece), planned(Plan) }

    /// What the player loads by itself: the picture, a sound, or all in one when the file has them together.
    private struct List {
        var name: String
        var tracks: Set<UInt32>
        var isVideo: Bool
        var heads: [Data] = []
        /// Not in a piece, by time.
        var bits: [Bit] = []
        var items: [Item] = []
        /// What the pieces have, and how far the items go, on the film's clock.
        var made = Parts<Double>()
        var reached: Double?
        /// The last item the player asked for, and whether it came to it from elsewhere: it has not what was before then.
        var asked: (number: Int, lands: Bool)?
        /// How much came, and in how many parts a piece can begin with.
        var came = (seconds: 0.0, starts: 0)
        var step: Double { came.starts > 0 ? came.seconds / Double(came.starts) : 6 }
        /// A part planned this long has a picture that stands alone, going by the pieces so far; a sound always has. In
        /// whole steps, or the plans would go another way than the film does.
        var planned: Double {
            let longest = items.reduce(0) { if case .made(let piece) = $1 { max($0, piece.length) } else { $0 } }
            return step * max(1, (max(6, (isVideo ? 2 : 1) * longest) / step - 0.1).rounded(.up))
        }
    }

    /// The film's time and the player's: that begins at 0, and knows nothing of holes that were closed up.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var cuts: [(from: Double, removed: Double)] = []

        func begin(at start: Double) { lock.withLock { cuts = [(start, start - lead)] } }
        func cut(_ hole: Range<Double>) {
            lock.withLock {
                guard !cuts.contains(where: { abs($0.from - hole.upperBound) < gap }) else { return }
                cuts.append((hole.upperBound, cuts[cuts.count - 1].removed + hole.upperBound - hole.lowerBound))
            }
        }
        func removed(at time: Double) -> Double { lock.withLock { (cuts.last { $0.from <= time + gap } ?? cuts.first)?.removed ?? 0 } }
        func time(at place: Double) -> Double {
            lock.withLock { place + lead + ((cuts.last { place + lead + $0.removed >= $0.from - 0.001 } ?? cuts.first)?.removed ?? -lead) }
        }
    }

    /// A hole longer than this is one.
    private static let gap = 0.3
    /// Pictures may be decoded a little before the first is shown: time does not begin at 0.
    private static let lead = 10.0
    private static let slack = 0.05

    private var fragments: GrowingFragments
    private let read: GrowingFragments.Read
    private let ask: @Sendable () async -> FilmTimes?
    private let tell: @Sendable ([Double]) async -> Void
    private var server: LoopbackServer?
    private var reading: Task<Void, Never>?
    private var asking: Task<Void, Never>?
    private var head: GrowingFragments.Head?
    private var early: [(GrowingFragments.Segment, GrowingFragments.Head)] = []
    private var lists: [List] = []
    /// What any track has.
    private var all = Parts<Double>()
    /// What its engine says of it.
    private var film: FilmTimes?
    private nonisolated let clock = Clock()
    private var target = 6.0
    private var lastNews = Date()
    private var isOver = false
    private var isListed = false
    /// Where the list begins, on the film's clock.
    private var begins = 0.0
    /// Where the playlist ends, if it does.
    private var end: Double?
    /// By list and number: the player waits for these, the newest first; and of them those that do not come as they are listed.
    private var awaited: [[Int]] = []
    private var stuck: Set<[Int]> = []
    public var isStuck: Bool { !stuck.isEmpty }
    /// Why nothing more comes, when the file is not whole.
    public private(set) var failure: Error?
    private let from: Double?

    /// - Parameter time: where it begins, on the film's clock; it may be a little before. Nil: at its beginning, or where
    ///   the recording of a broadcast began.
    public init(_ file: ArrivingFile, from time: Double? = nil) {
        self.init(file.places(), file.places(), from: time, film: { await file.film }, waits: { await file.waits(at: $0) })
    }

    /// Two ways to read the same file: one of them waits for what comes next.
    public init(_ next: @escaping GrowingFragments.Read, _ read: @escaping GrowingFragments.Read, from time: Double? = nil,
                film: @escaping @Sendable () async -> FilmTimes? = { nil }, waits: @escaping @Sendable ([Double]) async -> Void = { _ in }) {
        fragments = GrowingFragments(next)
        (self.read, from, ask, tell) = (read, time, film, waits)
    }

    // MARK: Opening

    /// Waits until something can be played, and returns the address.
    public func open() async throws -> URL {
        film = await ask()
        reading = Task { await follow() }
        asking = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                film = await ask()
            }
        }
        // What is there already is put in order first.
        while early.isEmpty || !isOver && Date().timeIntervalSince(lastNews) < 0.3 {
            if isOver, early.isEmpty { throw failure ?? Unsuitable() }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        arrange()
        while !lists.allSatisfy({ !$0.items.isEmpty }), !isOver { try await Task.sleep(nanoseconds: 50_000_000) }
        lists.removeAll { $0.items.isEmpty }
        close()
        target = max(target, lists.flatMap(\.items).map(Self.length).max() ?? 0).rounded(.up)
        let server = LoopbackServer { [weak self] path in await self?.answer(path) ?? .init(status: 404) }
        self.server = server
        let address = try await server.start()
        if reading == nil { server.stop(); throw CancellationError() }
        return address.appendingPathComponent("film.m3u8")
    }

    /// Where the player begins, on its clock.
    public var start: Double { max(0, place(of: from ?? (film?.isLive == true ? all.here.first?.lowerBound ?? 0 : clock.time(at: 0)))) }

    /// The player's time for one of the film, and back: another opening may leave out other parts.
    public nonisolated func place(of time: Double) -> Double { time - clock.removed(at: time) - Self.lead }
    public nonisolated func time(at place: Double) -> Double { clock.time(at: place) }

    /// How much there is to play from a place on, in seconds.
    public func ahead(of place: Double) -> Double {
        let time = clock.time(at: place)
        return all.here.first { $0.lowerBound <= time + Self.gap && $0.upperBound > time }.map { $0.upperBound - time } ?? 0
    }

    /// Nothing more comes.
    public var isWhole: Bool { isOver }

    /// The film is longer than it was listed.
    public var goesOn: Bool { end.map { all.here.last?.upperBound ?? 0 > $0 + 1 } ?? false }

    public func stop() {
        reading?.cancel()
        reading = nil
        asking?.cancel()
        server?.stop()
    }

    private func follow() async {
        while !Task.isCancelled {
            var fragments = fragments, next: GrowingFragments.Item?
            do { next = try await fragments.next() } catch { failure = error }
            guard let item = next else { break }
            self.fragments = fragments
            lastNews = Date()
            switch item {
            case .head(let new): head = new
            case .segment(let segment): if let head { isListed ? add(segment, head) : early.append((segment, head)) }
            }
        }
        // The file is whole, or nothing more comes.
        isOver = true
        if isListed { extend() }
    }

    // MARK: The playlists

    private func arrange() {
        let tracks = early.last?.1.tracks ?? [], isMixed = early.contains { $0.0.parts.count > 1 }
        if isMixed || tracks.count == 1 { lists = [List(name: "v", tracks: Set(tracks.map(\.id)), isVideo: tracks.contains(where: \.isVideo))] } else {
            var sounds = 0
            for track in tracks {
                lists.append(List(name: track.isVideo ? "v" : "a\(sounds)", tracks: [track.id], isVideo: track.isVideo))
                if !track.isVideo { sounds += 1 }
            }
        }
        for (segment, head) in early { insert(segment, head) }
        early = []
        isListed = true
        let filled = lists
        list(from: all.here.first?.lowerBound ?? 0)
        if let first = before {
            lists = filled
            list(from: first)
        }
    }

    private func list(from begin: Double) {
        clock.begin(at: begin)
        begins = begin
        for index in lists.indices { lists[index].reached = begin }
        extend()
    }

    /// Where it could begin, if that is before what is listed. Of a broadcast there has to be enough: the system's player
    /// begins three of its longest segments before the end, and waits there if nothing has come of it.
    private var before: Double? {
        guard let film, !isOver, let last = all.here.last else { return nil }
        // The earliest of a broadcast is gone before the player has it.
        let first = film.span.lowerBound + (film.isLive ? 10 : 0), longest = max(target, lists.map(\.planned).max() ?? 0).rounded(.up)
        guard first < begins - Self.gap, !film.isLive || last.upperBound - last.lowerBound > 3 * longest + 1 else { return nil }
        return first
    }

    /// One can look back further than it is listed, once it is opened again.
    public var looksBack: Bool { isListed && before != nil }

    private func add(_ segment: GrowingFragments.Segment, _ head: GrowingFragments.Head) {
        insert(segment, head)
        extend()
    }

    private func insert(_ segment: GrowingFragments.Segment, _ head: GrowingFragments.Head) {
        for part in segment.parts where part.start < part.end {
            // Less than a hole between two is none.
            let from = all.here.last { $0.upperBound <= part.start }.map { part.start - $0.upperBound < Self.gap ? $0.upperBound : part.start } ?? part.start
            let to = all.here.first { $0.lowerBound >= part.end }.map { $0.lowerBound - part.end < Self.gap ? $0.lowerBound : part.end } ?? part.end
            all.add(from..<to)
        }
        guard let index = lists.firstIndex(where: { list in segment.parts.contains { list.tracks.contains($0.track) } }) else { return }
        let leading = head.tracks.first { $0.isVideo && lists[index].tracks.contains($0.id) }?.id, slack = Self.slack
        guard let part = segment.parts.first(where: { $0.track == leading }) ?? segment.parts.first, part.start < part.end else { return }
        // A piece has it.
        if !lists[index].made.missing(in: part.start..<part.end).contains(where: { $0.upperBound - $0.lowerBound > slack }) { return }
        let data = head.data(lists[index].tracks)
        let own = lists[index].heads.firstIndex(of: data) ?? lists[index].heads.count
        if own == lists[index].heads.count { lists[index].heads.append(data) }
        // The same part again, or a better one.
        lists[index].bits.removeAll { $0.start >= part.start - slack && $0.end <= part.end + slack }
        if lists[index].bits.contains(where: { $0.start <= part.start + slack && $0.end >= part.end - slack }) { return }
        let bit = Bit(segment: segment, head: own, start: part.start, end: part.end, isSync: part.isSync)
        lists[index].came.seconds += bit.end - bit.start
        if bit.isSync || !lists[index].isVideo { lists[index].came.starts += 1 }
        lists[index].bits.insert(bit, at: lists[index].bits.lastIndex { $0.start <= bit.start }.map { $0 + 1 } ?? 0)
    }

    /// Makes pieces of what waits behind the last item: each begins with a picture that stands alone, as far as there is
    /// one. Between them comes what is still missing.
    private func extend() {
        guard end == nil else { return }
        for index in lists.indices {
            let least = lists[index].isVideo ? 2.0 : 4.0, reached = lists[index].reached ?? 0
            // Those before it came for a plan.
            let first = lists[index].bits.firstIndex { $0.end > reached + Self.slack } ?? lists[index].bits.count
            let bits = Array(lists[index].bits[first...])
            var from = 0
            guard !bits.isEmpty else { continue }
            if bits[0].start > reached + Self.gap { hole(index, reached..<bits[0].start, head: bits[0].head) }
            for next in 1...bits.count {
                let group = bits[from..<next], length = group[next - 1].end - group[from].start
                let isHole = next < bits.count && bits[next].start > bits[next - 1].end + Self.gap
                if next < bits.count {
                    guard bits[next].head != bits[from].head || isHole || bits[next].isSync && length >= least else { continue }
                } else { guard isOver || !lists[index].isVideo && length >= least else { continue } }
                let part = bits[from].start..<bits[next - 1].end
                lists[index].items.append(.made(Piece(segments: group.map(\.segment), head: bits[from].head, back: clock.removed(at: part.lowerBound), length: length)))
                lists[index].made.add(part)
                lists[index].reached = part.upperBound
                if isHole { hole(index, part.upperBound..<bits[next].start, head: bits[from].head) }
                from = next
            }
            lists[index].bits.removeSubrange(first..<(first + from))
        }
    }

    /// A list goes on after a hole: what is still to come of it is listed, the rest is closed up, unless another track has it.
    private func hole(_ index: Int, _ part: Range<Double>, head: Int) {
        func long(_ parts: [Range<Double>]) -> [Range<Double>] { parts.filter { $0.upperBound - $0.lowerBound > Self.gap } }
        let holes = long(all.missing(in: part)), lost = Parts(film?.lost ?? []), coming = film == nil || isOver ? [] : long(lost.missing(in: part))
        for hole in holes { Parts(coming).missing(in: hole).filter { $0.upperBound - $0.lowerBound > Self.slack }.forEach(clock.cut) }
        for part in coming { plan(index, part, head: head) }
        lists[index].reached = max(lists[index].reached ?? 0, part.upperBound)
    }

    private func plan(_ index: Int, _ part: Range<Double>, head: Int) {
        let length = lists[index].planned, slack = max(Self.slack, lists[index].step / 4)
        var at = part.lowerBound
        while at < part.upperBound - Self.slack {
            let next = part.upperBound - at - length < max(1, slack) ? part.upperBound : at + length
            lists[index].items.append(.planned(Plan(part: at..<next, slack: slack, isFirst: at == part.lowerBound, isLast: next == part.upperBound, head: head)))
            at = next
        }
        lists[index].reached = max(lists[index].reached ?? 0, part.upperBound)
    }

    /// Lists the rest, when somebody says where it ends.
    private func close() {
        guard !isOver, film?.isLive != true, let end = film?.span.upperBound ?? head?.end, end > (all.here.last?.upperBound ?? 0) - 1 else { return }
        for index in lists.indices {
            let last = lists[index].items.last.map { if case .made(let piece) = $0 { piece.head } else { 0 } } ?? 0
            let from = lists[index].reached ?? end
            if from < end { plan(index, from..<end, head: lists[index].bits.last { $0.end > from }?.head ?? last) }
        }
        self.end = end
    }

    private static func length(_ item: Item) -> Double {
        switch item {
        case .made(let piece): piece.length
        case .planned(let plan): plan.part.upperBound - plan.part.lowerBound
        }
    }

    private static func head(_ item: Item) -> Int {
        switch item {
        case .made(let piece): piece.head
        case .planned(let plan): plan.head
        }
    }

    /// What came for a part that was listed before, once all of it is there.
    private func planned(_ list: Int, _ number: Int, _ plan: Plan, lands: Bool) async -> Piece? {
        let own = [list, number]
        awaited.insert(own, at: 0)
        defer {
            stuck.remove(own)
            if let index = awaited.firstIndex(of: own) { awaited.remove(at: index) }
        }
        await tell(awaited.compactMap {
            guard case .planned(let plan) = lists[$0[0]].items[$0[1]] else { return nil }
            // What there is of it is not waited for.
            let missing = Parts(lists[$0[0]].bits.map { $0.start..<$0.end }).missing(in: plan.part)
            return (missing.first { $0.upperBound - $0.lowerBound > Self.gap } ?? plan.part).lowerBound
        })
        while reading != nil, !Task.isCancelled {
            let (piece, doesCome) = came(list, plan, lands: lands)
            if let piece { return piece }
            if doesCome { stuck.remove(own) } else { stuck.insert(own) }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    /// - Returns: nil: not whole yet; and whether it still can be.
    private func came(_ list: Int, _ plan: Plan, lands: Bool) -> (piece: Piece?, doesCome: Bool) {
        let bits = lists[list].bits, part = plan.part
        let starts = bits.indices.filter { !lists[list].isVideo || bits[$0].isSync }
        var from = plan.isFirst ? bits.firstIndex { $0.end > part.lowerBound + Self.slack } : starts.first { bits[$0].start >= part.lowerBound - plan.slack }
        let next = plan.isLast ? bits.firstIndex { $0.start >= part.upperBound - Self.slack } : starts.first { bits[$0].start >= part.upperBound - plan.slack }
        // The film may end a little before it was said to.
        let end = film.map { $0.isLive ? part.upperBound : min(part.upperBound, $0.span.upperBound) } ?? part.upperBound
        // Whoever comes from elsewhere gets it from before its beginning.
        if lands, !plan.isFirst, let before = starts.last(where: { bits[$0].start < part.lowerBound }),
           !Parts(bits[before...].map { $0.start..<$0.end }).missing(in: bits[before].start..<part.lowerBound).contains(where: { $0.upperBound - $0.lowerBound > Self.slack }) {
            from = before
        }
        if !plan.isFirst, from ?? bits.count >= next ?? bits.count {
            // What began before it reaches over all of it, and went with the part before.
            if !Parts(bits.map { $0.start..<$0.end }).missing(in: part.lowerBound..<end).contains(where: { $0.upperBound - $0.lowerBound > Self.gap }) {
                return (Piece(segments: [], head: plan.head, back: 0, length: 0), true)
            }
        }
        if let from, from < next ?? bits.count {
            let group = bits[from..<(next ?? bits.count)], last = group[group.endIndex - 1]
            // What lies before its first picture went with the part before.
            let isWhole = zip(group, group.dropFirst()).allSatisfy { $1.start <= $0.end + Self.gap }
                && !Parts(bits[..<from].map { $0.start..<$0.end }).missing(in: part.lowerBound..<max(part.lowerBound, group[from].start)).contains { $0.upperBound - $0.lowerBound > Self.gap }
            // Where each segment stands alone, so will the next: it is not waited for. After the film's last there is none,
            // and before a piece none is missing.
            let follows = next.map { bits[$0].start <= last.end + Self.gap } ?? false
            let isPiece = lists[list].made.here.contains { $0.lowerBound <= last.end + Self.gap && $0.upperBound > last.end }
            let isAll = isOver || self.end.map { last.end >= $0 - Self.gap } ?? false || (plan.isLast ? last.end >= end - Self.gap
                : follows || last.end >= part.upperBound - plan.slack && (isPiece || group.allSatisfy { $0.isSync || !lists[list].isVideo }))
            if isWhole, isAll {
                guard group.allSatisfy({ $0.head == plan.head }) else { return (nil, false) }
                return (Piece(segments: group.map(\.segment), head: plan.head, back: clock.removed(at: group[from].start), length: last.end - group[from].start), true)
            }
            // Nobody says that it still comes.
            if film == nil, next != nil { return (nil, false) }
        } else if film == nil, next != nil { return (nil, false) }
        let isLost = film?.lost.contains { min($0.upperBound, part.upperBound) - max($0.lowerBound, part.lowerBound) > Self.gap } ?? false
        return (nil, !isOver && !isLost && part.lowerBound < end - Self.slack)
    }

    // MARK: What the player asks

    private func answer(_ path: String) async -> LoopbackServer.Answer {
        let playlist = "application/vnd.apple.mpegurl", parts = path.split(separator: "/").map(String.init)
        guard reading != nil, let first = parts.first else { return .init(status: 404) }
        if first == "film.m3u8" { return .init(type: playlist, body: Data(main().utf8)) }
        guard parts.count == 2, let list = lists.first(where: { $0.name == first }) else { return .init(status: 404) }
        if parts[1] == "list.m3u8" { return .init(type: playlist, body: Data(text(list).utf8)) }
        guard let number = Int(parts[1].prefix { $0 != "." }) else { return .init(status: 404) }
        if parts[1].hasSuffix(".head"), list.heads.indices.contains(number) { return .init(type: "video/mp4", body: list.heads[number]) }
        let index = lists.firstIndex { $0.name == first }!
        guard list.items.indices.contains(number) else { return .init(status: 404) }
        if list.asked?.number != number { lists[index].asked = (number, list.asked?.number != number - 1) }
        let lands = lists[index].asked!.lands
        switch list.items[number] {
        case .made(let piece): return await data(piece).map { .init(type: "video/mp4", body: $0) } ?? .init(status: 503)
        case .planned(let plan): return .init(type: "video/mp4", later: { [weak self] in await self?.waited(index, number, plan, lands: lands) })
        }
    }

    private func waited(_ list: Int, _ number: Int, _ plan: Plan, lands: Bool) async -> Data? {
        guard let piece = await planned(list, number, plan, lands: lands) else { return nil }
        return await data(piece)
    }

    private func data(_ piece: Piece) async -> Data? {
        var out = Data()
        for segment in piece.segments {
            guard let data = try? await read(segment.offset, segment.size), data.count == segment.size else { return nil }
            out.append(segment.moved(data, back: piece.back))
        }
        return out
    }

    /// Without this it begins near the end of what there is, as a broadcast does; the player's own `seek` before it is
    /// ready is lost to that. At the beginning of the piece there: an exact place is not taken in the first seconds.
    private var beginning: String { String(format: "#EXT-X-START:TIME-OFFSET=%.3f", start) }

    private func main() -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"] + (end == nil ? [beginning] : [])
        let sounds = lists.contains(where: \.isVideo) ? lists.filter { !$0.isVideo } : []
        for (number, sound) in sounds.enumerated() {
            lines.append("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"sound\",NAME=\"\(number + 1)\",DEFAULT=\(number == 0 ? "YES" : "NO"),AUTOSELECT=YES,URI=\"\(sound.name)/list.m3u8\"")
        }
        let main = lists.first(where: \.isVideo) ?? lists[0]
        let pieces = main.items.compactMap { if case .made(let piece) = $0 { piece } else { nil } }
        let bytes = pieces.reduce(0) { $0 + $1.segments.reduce(0) { $0 + $1.size } }, seconds = pieces.reduce(0) { $0 + $1.length }
        var stream = "#EXT-X-STREAM-INF:BANDWIDTH=\(max(500_000, Int(Double(bytes) * 12 / max(1, seconds)))),CLOSED-CAPTIONS=NONE"
        if let picture = head?.tracks.first(where: \.isVideo), picture.width > 0 { stream += ",RESOLUTION=\(picture.width)x\(picture.height)" }
        if !sounds.isEmpty { stream += ",AUDIO=\"sound\"" }
        return (lines + [stream, "\(main.name)/list.m3u8", ""]).joined(separator: "\n")
    }

    private func text(_ list: List) -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-TARGETDURATION:\(Int(target))", "#EXT-X-MEDIA-SEQUENCE:0"] + (end == nil ? ["#EXT-X-PLAYLIST-TYPE:EVENT", beginning] : ["#EXT-X-PLAYLIST-TYPE:VOD"])
        var head: Int?
        for (number, item) in list.items.enumerated() {
            let own = Self.head(item), length = Self.length(item)
            if own != head { lines.append("#EXT-X-MAP:URI=\"\(own).head\"") }
            head = own
            lines += [String(format: "#EXTINF:%.5f,", length), "\(number).m4s"]
        }
        if isOver || end != nil { lines.append("#EXT-X-ENDLIST") }
        return (lines + [""]).joined(separator: "\n")
    }
}

#if canImport(AVFoundation)
extension AVPlayer {
    /// To be called when a `GrowingMovie` begins and whenever `timeControlStatus` changes. What there is of it lies here
    /// already, so waiting for more only makes the beginning late: two seconds are enough. While it plays the system
    /// decides again: with so little ahead it stands still for good where the quality changes.
    public func waitsShort() {
        currentItem?.preferredForwardBufferDuration = timeControlStatus == .playing ? 0 : 2
    }
}
#endif
