import AVFoundation
import DMCore
import DMMedia
import XCTest

/// A file nobody knows the length of, played by the system's player while it is written.
final class GrowingMovieTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws { folder = FileManager.default.temporaryDirectory.appendingPathComponent("growing-\(UUID().uuidString)") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    /// Reads as `ArrivingFile` does: waits for what is not there yet, until the file is whole.
    private final class Reader: @unchecked Sendable {
        let file: RecordedFile
        private let lock = NSLock()
        private var isWhole = false
        init(_ file: RecordedFile) { self.file = file }
        private var isStopped = false
        func finish() async throws {
            try await file.finish()
            lock.withLock { isWhole = true }
        }
        /// Its download was paused.
        func stop() { lock.withLock { isStopped = true } }
        func read(_ offset: Int64, _ count: Int) async throws -> Data {
            while true {
                try Task.checkCancellation()
                let whole = lock.withLock { isWhole }
                if whole || file.contents.bytes >= offset + Int64(count) {
                    let handle = try FileHandle(forReadingFrom: file.url)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: UInt64(offset))
                    return try handle.read(upToCount: count) ?? Data()
                }
                if lock.withLock({ isStopped }) { throw ArrivingFileError.stopped }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    @MainActor
    private final class Watcher {
        let item: AVPlayerItem, player: AVPlayer
        private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        private(set) var seen: [(number: Int, time: Double)] = []
        private(set) var ended = false
        private var token: NSObjectProtocol?
        private var pace: NSKeyValueObservation?

        init(_ url: URL) {
            item = AVPlayerItem(url: url)
            player = AVPlayer(playerItem: item)
            // As `FilePlayer` does.
            player.waitsShort()
            pace = player.observe(\.timeControlStatus) { player, _ in Task { @MainActor in player.waitsShort() } }
            player.isMuted = true
            item.add(output)
            token = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.ended = true } }
        }

        func watch(_ what: String, seconds: Double = 25, until done: () -> Bool) async throws {
            let end = Date().addingTimeInterval(seconds)
            while !done() {
                if Date() > end || item.status == .failed {
                    throw MediaError("\(what): \(item.error.map { "\($0)" } ?? "too slow"), at \(player.currentTime().seconds), \(seen.count) seen \(item.errorLog()?.events.map { "\($0.errorStatusCode) \($0.errorComment ?? "")" } ?? [])")
                }
                let time = player.currentTime()
                if output.hasNewPixelBuffer(forItemTime: time) {
                    var shown = CMTime.zero
                    if let image = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &shown) { seen.append((MediaRecordingTests.number(image), shown.seconds)) }
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        func close() {
            token.map(NotificationCenter.default.removeObserver)
            pace = nil
            player.replaceCurrentItem(with: nil)
        }
    }

    /// The player asks again from time to time: between two of its requests nothing is stuck.
    private func stuck(_ movie: GrowingMovie) async throws -> Bool {
        for _ in 0..<100 {
            if await movie.isStuck { return true }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// Begins with little, goes on over another quality and over the end of the recording, and ends when the film does.
    @MainActor
    func testPlayedWhileItIsRecorded() async throws {
        let (low, high, sound) = try await MediaRecordingTests().media()
        let file = RecordedFile(folder.appendingPathComponent("1.mp4")), reader = Reader(file)
        file.open(buffer: 0, type: "video/mp4")
        file.open(buffer: 1, type: "audio/mp4")
        func feed(_ i: Int, _ video: [Data]) {
            file.append(video[i], buffer: 0)
            file.append(sound[i], buffer: 1)
        }
        for i in 0...5 { feed(i, low) }
        let movie = GrowingMovie(reader.read, reader.read), watcher = Watcher(try await movie.open())
        watcher.player.play()
        try await watcher.watch("begins") { watcher.player.currentTime().seconds > 0.5 }
        file.append(high[0], buffer: 0)
        feed(6, high)
        try await reader.finish()
        try await watcher.watch("plays to the end") { watcher.ended }
        XCTAssertEqual(watcher.item.duration.seconds, 12, accuracy: 0.3)
        XCTAssertLessThan(watcher.seen.first?.number ?? 99, 15)
        XCTAssertGreaterThan(watcher.seen.last?.number ?? 0, 290)
        XCTAssertGreaterThan(watcher.seen.count, 200)
        for (number, time) in watcher.seen { XCTAssertEqual(Double(number) / 25, time, accuracy: 0.05) }
        watcher.close()
        await movie.stop()
    }

    /// Much is there already, and more to come: it begins at the beginning all the same, or where it was before, and not
    /// where a broadcast would.
    @MainActor
    func testBeginsWhereItShould() async throws {
        let (low, _, sound) = try await MediaRecordingTests().media()
        let file = RecordedFile(folder.appendingPathComponent("1.mp4")), reader = Reader(file)
        file.open(buffer: 0, type: "video/mp4")
        file.open(buffer: 1, type: "audio/mp4")
        for round in 0..<5 {
            for i in low.indices {
                file.append(low[i], buffer: 0, placement: .init(offset: Double(round) * 12))
                file.append(sound[i], buffer: 1, placement: .init(offset: Double(round) * 12))
            }
        }
        for place in [0, 0.4, 3, 7, 20.3, 41] {
            let movie = GrowingMovie(reader.read, reader.read, from: place), watcher = Watcher(try await movie.open())
            watcher.player.play()
            try await watcher.watch("begins at \(place)") { watcher.seen.count > 10 }
            XCTAssertEqual(watcher.seen[0].time, place - 1, accuracy: 1.3)
            watcher.close()
            await movie.stop()
        }
    }

    /// The page said how long it becomes: it is no broadcast then. The player shows the whole length at once, waits where
    /// the recording is slow, and leaves nothing out.
    @MainActor
    func testKnowsItsLengthWhileItIsRecorded() async throws {
        let (low, _, sound) = try await MediaRecordingTests().media()
        let file = RecordedFile(folder.appendingPathComponent("1.mp4")), reader = Reader(file)
        file.open(buffer: 0, type: "video/mp4")
        file.open(buffer: 1, type: "audio/mp4")
        func feed(_ i: Int) {
            file.append(low[i], buffer: 0)
            file.append(sound[i], buffer: 1)
        }
        // The first is the head.
        for i in 0...1 { feed(i) }
        // Said late: the file has its own head already.
        file.lasts(12)
        for i in 2...3 { feed(i) }
        let movie = GrowingMovie(reader.read, reader.read), watcher = Watcher(try await movie.open())
        watcher.player.play()
        try await watcher.watch("begins") { watcher.player.currentTime().seconds > 0.5 }
        XCTAssertEqual(watcher.item.duration.seconds, 12, accuracy: 0.1)
        for i in 4...5 { feed(i) }
        try await watcher.watch("waits for the rest") { watcher.player.currentTime().seconds > 3 && watcher.player.timeControlStatus == .waitingToPlayAtSpecifiedRate }
        feed(6)
        try await reader.finish()
        try await watcher.watch("plays to the end") { watcher.ended }
        let isStuck = await movie.isStuck, goesOn = await movie.goesOn
        XCTAssertFalse(isStuck)
        XCTAssertFalse(goesOn)
        for (number, time) in watcher.seen { XCTAssertEqual(Double(number) / 25, time, accuracy: 0.05) }
        XCTAssertGreaterThan(watcher.seen.count, 240)
        XCTAssertGreaterThan(watcher.seen.last?.number ?? 0, 290)
        watcher.close()
        await movie.stop()
    }

    /// Its download is paused while it plays: the player hears that no more comes, and what there is is played to its end.
    @MainActor
    func testStopsWhereItsDownloadDid() async throws {
        let (low, _, sound) = try await MediaRecordingTests().media()
        let file = RecordedFile(folder.appendingPathComponent("1.mp4")), reader = Reader(file)
        file.open(buffer: 0, type: "video/mp4")
        file.open(buffer: 1, type: "audio/mp4")
        file.lasts(12)
        for i in 0...3 {
            file.append(low[i], buffer: 0)
            file.append(sound[i], buffer: 1)
        }
        var movie = GrowingMovie(reader.read, reader.read), watcher = Watcher(try await movie.open())
        watcher.player.play()
        try await watcher.watch("begins") { watcher.player.currentTime().seconds > 0.5 }
        reader.stop()
        try await watcher.watch("waits") { watcher.player.currentTime().seconds > 3 && watcher.player.timeControlStatus == .waitingToPlayAtSpecifiedRate }
        let isStuck = await movie.isStuck, place = watcher.player.currentTime().seconds
        XCTAssertTrue(isStuck)
        watcher.close()
        await movie.stop()
        movie = GrowingMovie(reader.read, reader.read, from: place)
        watcher = Watcher(try await movie.open())
        await watcher.player.seek(to: CMTime(seconds: place, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
        watcher.player.play()
        try await watcher.watch("plays the rest") { watcher.ended }
        XCTAssertEqual(watcher.item.duration.seconds, 6, accuracy: 0.1)
        let failure = await movie.failure, goesOn = await movie.goesOn
        XCTAssertTrue(failure is ArrivingFileError)
        XCTAssertFalse(goesOn)
        watcher.close()
        await movie.stop()
    }

    /// Looked for ahead of the recording, in the middle and at the very end: it waits there, and goes on there.
    @MainActor
    func testLooksAheadOfTheRecording() async throws {
        let (low, _, sound) = try await MediaRecordingTests().media()
        for place in [7.0, 12] {
            let file = RecordedFile(folder.appendingPathComponent("\(place).mp4")), reader = Reader(file)
            file.open(buffer: 0, type: "video/mp4")
            file.open(buffer: 1, type: "audio/mp4")
            file.lasts(12)
            func feed(_ i: Int) {
                file.append(low[i], buffer: 0)
                file.append(sound[i], buffer: 1)
            }
            for i in 0...3 { feed(i) }
            let movie = GrowingMovie(reader.read, reader.read), watcher = Watcher(try await movie.open())
            watcher.player.play()
            try await watcher.watch("begins") { watcher.player.currentTime().seconds > 0.5 }
            watcher.player.seek(to: CMTime(seconds: place, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            try await watcher.watch("waits") { watcher.player.timeControlStatus == .waitingToPlayAtSpecifiedRate }
            let before = watcher.seen.count
            for i in 4...6 { feed(i) }
            try await reader.finish()
            try await watcher.watch("ends") { watcher.ended }
            XCTAssertEqual(watcher.player.currentTime().seconds, 12, accuracy: 0.1)
            if place < 12 { XCTAssertEqual(watcher.seen.dropFirst(before).first?.time ?? 0, place, accuracy: 0.2) }
            let isStuck = await movie.isStuck
            XCTAssertFalse(isStuck)
            watcher.close()
            await movie.stop()
        }
    }

    /// What comes is not what was listed (another quality; the end before its time): it plays that far and says so, and
    /// goes on once it is opened again.
    @MainActor
    func testOpenedAgainWhereItIsOtherwise() async throws {
        let (low, high, sound) = try await MediaRecordingTests().media()
        let file = RecordedFile(folder.appendingPathComponent("1.mp4")), reader = Reader(file)
        file.open(buffer: 0, type: "video/mp4")
        file.open(buffer: 1, type: "audio/mp4")
        file.lasts(20)
        func feed(_ i: Int, _ video: [Data]) {
            file.append(video[i], buffer: 0)
            file.append(sound[i], buffer: 1)
        }
        for i in 0...2 { feed(i, low) }
        var movie = GrowingMovie(reader.read, reader.read), watcher = Watcher(try await movie.open())
        watcher.player.play()
        try await watcher.watch("begins") { watcher.player.currentTime().seconds > 0.5 }
        file.append(high[0], buffer: 0)
        for i in 3...6 { feed(i, high) }
        try await watcher.watch("stops at the other quality") { watcher.player.currentTime().seconds > 1.5 && watcher.player.timeControlStatus == .waitingToPlayAtSpecifiedRate }
        var isStuck = try await stuck(movie)
        XCTAssertTrue(isStuck)
        let place = watcher.player.currentTime().seconds
        watcher.close()
        await movie.stop()
        // As `FilePlayer` does.
        movie = GrowingMovie(reader.read, reader.read, from: place)
        watcher = Watcher(try await movie.open())
        let length = try await watcher.item.asset.load(.duration).seconds
        XCTAssertEqual(length, 20, accuracy: 0.1)
        await watcher.player.seek(to: CMTime(seconds: place, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
        watcher.player.play()
        try await reader.finish()
        try await watcher.watch("plays what there is") { watcher.player.currentTime().seconds > 11 && watcher.player.timeControlStatus == .waitingToPlayAtSpecifiedRate }
        isStuck = try await stuck(movie)
        XCTAssertTrue(isStuck)
        XCTAssertEqual(watcher.seen.first?.time ?? 0, place, accuracy: 0.3)
        XCTAssertGreaterThan(watcher.seen.last?.number ?? 0, 290)
        for (number, time) in watcher.seen { XCTAssertEqual(Double(number) / 25, time, accuracy: 0.05) }
        watcher.close()
        await movie.stop()
    }

    /// The page began in the middle and loaded the beginning last; it is shown in order, without the hole.
    @MainActor
    func testPutInOrder() async throws {
        let (low, _, sound) = try await MediaRecordingTests().media()
        let file = RecordedFile(folder.appendingPathComponent("1.mp4")), reader = Reader(file)
        file.open(buffer: 0, type: "video/mp4")
        file.open(buffer: 1, type: "audio/mp4")
        for i in [0, 5, 6, 1, 2] {
            file.append(low[i], buffer: 0)
            file.append(sound[i], buffer: 1)
        }
        let movie = GrowingMovie(reader.read, reader.read), watcher = Watcher(try await movie.open())
        try await reader.finish()
        watcher.player.play()
        try await watcher.watch("plays to the end") { watcher.ended }
        XCTAssertEqual(watcher.item.duration.seconds, 8, accuracy: 0.3)
        for (number, time) in watcher.seen { XCTAssertEqual(Double(number < 100 ? number : number - 100) / 25, time, accuracy: 0.06, "\(number)") }
        XCTAssertGreaterThan(watcher.seen.count, 120)
        watcher.close()
        await movie.stop()
    }

    /// What the engine says of the film, and what it hears from the player.
    private final class Engine: @unchecked Sendable {
        private let lock = NSLock()
        private var said: FilmTimes?
        private var heard: [[Double]] = []
        init(_ film: FilmTimes) { said = film }
        var film: FilmTimes? {
            get { lock.withLock { said } }
            set { lock.withLock { said = newValue } }
        }
        var asked: [[Double]] { lock.withLock { heard } }
        func hear(_ places: [Double]) { lock.withLock { heard.append(places) } }
    }

    private func movie(_ reader: Reader, _ engine: Engine, from time: Double? = nil) -> GrowingMovie {
        GrowingMovie(reader.read, reader.read, from: time, film: { engine.film }, waits: { engine.hear($0) })
    }

    /// Two parts are left out, and the engine says they come: the whole length is shown, the player waits at them, the
    /// engine hears it, and nothing is opened again.
    @MainActor
    func testWaitsForWhatWasLeftOut() async throws {
        let (low, _, sound) = try await MediaRecordingTests().media()
        let file = RecordedFile(folder.appendingPathComponent("1.mp4")), reader = Reader(file), engine = Engine(FilmTimes(span: 0..<12))
        file.open(buffer: 0, type: "video/mp4")
        file.open(buffer: 1, type: "audio/mp4")
        func feed(_ i: Int) {
            file.append(low[i], buffer: 0)
            file.append(sound[i], buffer: 1)
        }
        for i in [0, 5, 1, 2] { feed(i) }
        let movie = movie(reader, engine), watcher = Watcher(try await movie.open())
        watcher.player.play()
        try await watcher.watch("begins") { watcher.player.currentTime().seconds > 0.5 }
        XCTAssertEqual(watcher.item.duration.seconds, 12, accuracy: 0.1)
        // The user drags to the end: that comes first.
        watcher.player.seek(to: CMTime(seconds: 10.5, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        try await watcher.watch("asks for the end") { engine.asked.contains { $0.first.map { $0 > 9.5 } ?? false } }
        feed(6)
        try await watcher.watch("plays the end") { watcher.seen.last?.number ?? 0 > 290 }
        // What is missing before it does not keep the film from ending.
        try await watcher.watch("ends") { watcher.ended }
        watcher.player.seek(to: CMTime(seconds: 3, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        watcher.player.play()
        try await watcher.watch("asks for the hole") { engine.asked.last?.first.map { abs($0 - 4) < 0.2 } ?? false }
        for i in [4, 3] { feed(i) }
        try await watcher.watch("plays through it") { watcher.player.currentTime().seconds > 9 }
        let isStuck = await movie.isStuck
        XCTAssertFalse(isStuck)
        for (number, time) in watcher.seen { XCTAssertEqual(Double(number) / 25, time, accuracy: 0.06, "\(number)") }
        XCTAssertEqual(Set(watcher.seen.map(\.number)).intersection(100..<200).count, 100, accuracy: 30)
        watcher.close()
        await movie.stop()
    }

    /// What does not come is closed up once the engine says so, and it goes on at the same place of the film.
    @MainActor
    func testClosesUpWhatIsLost() async throws {
        let (low, _, sound) = try await MediaRecordingTests().media()
        let file = RecordedFile(folder.appendingPathComponent("1.mp4")), reader = Reader(file), engine = Engine(FilmTimes(span: 0..<12))
        file.open(buffer: 0, type: "video/mp4")
        file.open(buffer: 1, type: "audio/mp4")
        for i in [0, 1, 2, 5, 6] {
            file.append(low[i], buffer: 0)
            file.append(sound[i], buffer: 1)
        }
        var movie = movie(reader, engine), watcher = Watcher(try await movie.open())
        watcher.player.play()
        try await watcher.watch("waits") { watcher.player.currentTime().seconds > 3 && watcher.player.timeControlStatus == .waitingToPlayAtSpecifiedRate }
        var isStuck = await movie.isStuck
        XCTAssertFalse(isStuck, "it still comes")
        engine.film = FilmTimes(span: 0..<12, lost: [4..<8])
        try await Task.sleep(nanoseconds: 1_500_000_000)
        isStuck = try await stuck(movie)
        XCTAssertTrue(isStuck)
        let time = movie.time(at: watcher.player.currentTime().seconds)
        XCTAssertEqual(time, 4, accuracy: 1)
        watcher.close()
        await movie.stop()
        movie = self.movie(reader, engine, from: time)
        watcher = Watcher(try await movie.open())
        XCTAssertEqual(movie.place(of: 9), 5, accuracy: 0.1)
        XCTAssertEqual(movie.time(at: 5), 9, accuracy: 0.1)
        let start = await movie.start
        await watcher.player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
        watcher.player.play()
        try await watcher.watch("plays the rest") { watcher.ended }
        XCTAssertEqual(watcher.item.duration.seconds, 8, accuracy: 0.2)
        XCTAssertGreaterThan(watcher.seen.last?.number ?? 0, 290)
        watcher.close()
        await movie.stop()
    }

    /// A broadcast: it begins where the recording did, and one can go back to what was before that.
    @MainActor
    func testLooksBackInABroadcast() async throws {
        let (low, _, sound) = try await MediaRecordingTests().media()
        let file = RecordedFile(folder.appendingPathComponent("1.mp4")), reader = Reader(file), engine = Engine(FilmTimes(span: 6.8..<60, isLive: true))
        file.open(buffer: 0, type: "video/mp4")
        file.open(buffer: 1, type: "audio/mp4")
        func feed(_ i: Int, _ round: Int) {
            file.append(low[i], buffer: 0, placement: .init(offset: Double(round) * 12))
            file.append(sound[i], buffer: 1, placement: .init(offset: Double(round) * 12))
        }
        feed(0, 0)
        for i in 1...6 { feed(i, 2) }
        // Too little for the system's player: at first there is only what is recorded.
        var movie = movie(reader, engine), watcher = Watcher(try await movie.open())
        watcher.player.play()
        try await watcher.watch("begins") { watcher.seen.count > 5 }
        XCTAssertEqual(movie.time(at: watcher.seen[0].time), 24, accuracy: 1.3)
        var looksBack = await movie.looksBack
        XCTAssertFalse(looksBack)
        for i in 1...6 { feed(i, 3) }
        try await watcher.watch("can look back") { watcher.player.currentTime().seconds > 2 }
        looksBack = await movie.looksBack
        XCTAssertTrue(looksBack)
        let time = movie.time(at: watcher.player.currentTime().seconds)
        watcher.close()
        await movie.stop()
        movie = self.movie(reader, engine, from: time)
        watcher = Watcher(try await movie.open())
        looksBack = await movie.looksBack
        XCTAssertFalse(looksBack)
        watcher.player.play()
        try await watcher.watch("begins again") { watcher.seen.count > 5 }
        XCTAssertEqual(movie.time(at: watcher.seen[0].time), time, accuracy: 2.5)
        // The list begins at 16.8: the earliest is gone before the player has it. No picture begins in its last part before
        // what was recorded.
        watcher.player.seek(to: CMTime(seconds: movie.place(of: 18), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        try await watcher.watch("asks for what was before") { engine.asked.contains { $0.first.map { abs($0 - 16.8) < 0.2 } ?? false } }
        let before = watcher.seen.count
        for i in 1...6 { feed(i, 1) }
        try await watcher.watch("plays that, and on") { watcher.seen.count > before + 200 }
        XCTAssertEqual(watcher.seen[before + 10].number, 160, accuracy: 25)
        let isStuck = await movie.isStuck
        XCTAssertFalse(isStuck)
        for i in 1...6 { feed(i, 4) }
        try await reader.finish()
        try await watcher.watch("knows its end") { watcher.item.duration.isNumeric }
        // (Not its `duration`: with the same lists that is 0.76 s too long once in many times.)
        try await watcher.watch("all of it is there") { abs((watcher.item.seekableTimeRanges.last?.timeRangeValue.end.seconds ?? 0) - (60 - 16.8)) < 0.5 }
        watcher.close()
        await movie.stop()
    }

    /// The first picture of this segment is one that needs those before it, or so it says.
    private func dependent(_ segment: Data) -> Data {
        var out = segment
        let trun = segment.range(of: Data("trun".utf8))!.upperBound, tfhd = segment.range(of: Data("tfhd".utf8))!.upperBound
        func flags(_ at: Int) -> Int { segment[(at + 1)..<(at + 4)].reduce(0) { $0 << 8 | Int($1) } }
        func size(_ flags: Int, _ bits: [Int]) -> Int { bits.reduce(0) { $0 + (flags & $1 != 0 ? 4 : 0) } }
        let own = flags(trun), rows = trun + 8 + size(own, [1, 4])
        let at = own & 4 != 0 ? trun + 8 + size(own, [1]) : own & 0x400 != 0 ? rows + size(own, [0x100, 0x200]) : tfhd + 8 + size(flags(tfhd), [2, 8, 0x10])
        out.replaceSubrange(at..<at + 4, with: [1, 1, 0, 0])
        return out
    }

    /// Pictures that stand alone come every two seconds at first and every twelve later, so nothing begins in some of the
    /// parts that were listed.
    @MainActor
    private func furtherApart(_ then: (GrowingMovie, Watcher, Engine, _ feed: () -> Void) async throws -> Void) async throws {
        let (low, _, sound) = try await MediaRecordingTests().media()
        let file = RecordedFile(folder.appendingPathComponent("1.mp4")), reader = Reader(file), engine = Engine(FilmTimes(span: 0..<36))
        file.open(buffer: 0, type: "video/mp4")
        file.open(buffer: 1, type: "audio/mp4")
        func feed(_ i: Int, _ round: Int) {
            file.append(round > 0 && i > 1 ? dependent(low[i]) : low[i], buffer: 0, placement: .init(offset: Double(round) * 12))
            file.append(sound[i], buffer: 1, placement: .init(offset: Double(round) * 12))
        }
        for i in 0...6 { feed(i, 0) }
        let movie = movie(reader, engine), watcher = Watcher(try await movie.open())
        watcher.player.play()
        try await watcher.watch("begins") { watcher.player.currentTime().seconds > 0.5 }
        try await then(movie, watcher, engine) { for round in 1...2 { for i in 1...6 { feed(i, round) } } }
        try await watcher.watch("ends") { watcher.ended }
        let isStuck = await movie.isStuck
        XCTAssertFalse(isStuck)
        watcher.close()
        await movie.stop()
    }

    /// The player goes on over such a part.
    @MainActor
    func testPicturesFurtherApart() async throws {
        try await furtherApart { _, watcher, _, feed in
            watcher.player.seek(to: CMTime(seconds: 9, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            feed()
            try await watcher.watch("plays") { watcher.player.currentTime().seconds > 9.5 }
            watcher.player.rate = 2
            try await watcher.watch("ends") { watcher.ended }
            for (number, time) in watcher.seen { XCTAssertEqual(Double(number) / 25, time.truncatingRemainder(dividingBy: 12), accuracy: 0.06, "\(number) at \(time)") }
            XCTAssertGreaterThan(Set(watcher.seen.map { Int($0.time * 25) }.filter { $0 > 250 }).count, 300)
        }
    }

    /// The user drags into such a part: what was asked for is there, and not only what begins after it.
    @MainActor
    func testDraggedBetweenPicturesFurtherApart() async throws {
        try await furtherApart { _, watcher, engine, feed in
            watcher.player.seek(to: CMTime(seconds: 30, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            try await watcher.watch("asks for that") { engine.asked.contains { $0.contains { $0 > 23 } } }
            let before = watcher.seen.count
            feed()
            try await watcher.watch("plays") { watcher.seen.count > before + 50 }
            let numbers = watcher.seen[before...].map(\.number)
            XCTAssertLessThan(numbers[0], 160)
            XCTAssertEqual(numbers, numbers.sorted())
        }
    }

    func testAnotherFileIsNone() async throws {
        let data = Data("nothing like a film, but long enough to be read".utf8)
        let read: GrowingFragments.Read = { data.subdata(in: min(data.count, Int($0))..<min(data.count, Int($0) + $1)) }
        do {
            _ = try await GrowingMovie(read, read).open()
            XCTFail("it opened")
        } catch { XCTAssertTrue(error is GrowingMovie.Unsuitable, "\(error)") }
    }
}
