import AVFoundation
import DMCore
import XCTest

/// What a page appends to its source buffers, put together into an MP4 that AVFoundation plays:
/// real H.264 (with reordered frames) and AAC, every picture numbered, read back one by one.
final class MediaRecordingTests: XCTestCase {
    static let seconds = 12, rate = 25, piece = 2
    private nonisolated(unsafe) static var made: (low: [Data], high: [Data], sound: [Data])?

    /// [0] is the initialization segment, then two seconds each.
    func media() async throws -> (low: [Data], high: [Data], sound: [Data]) {
        if let made = Self.made { return made }
        let made = (low: try await Self.video(width: 320, height: 180), high: try await Self.video(width: 640, height: 360), sound: try await Self.sound())
        XCTAssertEqual(made.low.count, 7)
        XCTAssertEqual(made.high.count, 7)
        Self.made = made
        return made
    }

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("recording-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func recording(_ types: String..., name: String = "1") -> RecordedFile {
        let file = RecordedFile(folder.appendingPathComponent(name + ".mp4")) { XCTFail("\($0)") }
        for (i, type) in types.enumerated() { file.open(buffer: i, type: type) }
        return file
    }

    private func check(_ url: URL, pictures: [Int], line: UInt = #line) async throws {
        let shown = try await Self.pictures(url)
        XCTAssertEqual(shown.map(\.number), pictures, line: line)
        for (i, picture) in shown.enumerated() { XCTAssertEqual(picture.time, Double(i) / Double(Self.rate), accuracy: 0.021, "picture \(i)", line: line) }
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertEqual(duration, Double(pictures.count) / Double(Self.rate), accuracy: 0.2, line: line)
    }

    /// Bytes cut anywhere, as a player that streams them does.
    private func feed(_ writer: RecordedFile, _ data: Data, buffer: Int, by size: Int = 7001, _ placement: RecordedFile.Placement = .init()) {
        var at = 0
        while at < data.count {
            writer.append(data.subdata(in: at..<min(data.count, at + size)), buffer: buffer, placement: placement)
            at += size
        }
    }

    func testPlayedThrough() async throws {
        let (low, _, sound) = try await media()
        let writer = recording("video/mp4", "audio/mp4")
        for i in 0..<7 {
            feed(writer, low[i], buffer: 0)
            if i < sound.count { feed(writer, sound[i], buffer: 1) }
        }
        let movie = try await writer.finish(), url = writer.url
        XCTAssertTrue(movie.hasVideo)
        XCTAssertEqual(movie.seconds, 12, accuracy: 0.1)
        XCTAssertEqual(movie.bytes, Int64(try Data(contentsOf: url).count))
        try await check(url, pictures: Array(0..<300))
        XCTAssertNotNil(try Data(contentsOf: url).range(of: Data("ctts".utf8)), "the test video has no reordered pictures")
        // The beep at the start of each second is where it was.
        let beeps = try await Self.beeps(url)
        XCTAssertGreaterThanOrEqual(beeps.count, 11)
        for (i, beep) in beeps.enumerated() { XCTAssertEqual(beep, Double(i), accuracy: 0.06) }
    }

    func testAnotherQualityInTheMiddle() async throws {
        let (low, high, _) = try await media()
        let writer = recording("video/mp4")
        for i in [0, 1, 2] { feed(writer, low[i], buffer: 0) }
        for i in [0, 3, 4] { feed(writer, high[i], buffer: 0) }
        for i in [0, 5, 6] { feed(writer, low[i], buffer: 0) }
        try await writer.finish()
        let url = writer.url
        try await check(url, pictures: Array(0..<300))
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0]
        let formats = try await track.load(.formatDescriptions)
        XCTAssertEqual(formats.map { CMVideoFormatDescriptionGetDimensions($0).width }.sorted(), [320, 640])
        let size = try await track.load(.naturalSize)
        XCTAssertEqual(size.width, 640)
    }

    /// The same part twice, a segment given up halfway, a better quality over what was there.
    func testReplacedParts() async throws {
        let (low, high, _) = try await media()
        let writer = recording("video/mp4")
        for i in [0, 1, 2, 2] { feed(writer, low[i], buffer: 0) }
        feed(writer, low[3].prefix(low[3].count / 2), buffer: 0)
        writer.reset(buffer: 0)
        for i in [3, 4, 5, 6] { feed(writer, low[i], buffer: 0) }
        for i in [0, 4] { feed(writer, high[i], buffer: 0) }
        try await writer.finish()
        try await check(writer.url, pictures: Array(0..<300))
    }

    /// A page sent elsewhere and back loads some of it again: the file does not grow by that, only by what is new or better.
    func testLoadedTwice() async throws {
        let (low, high, sound) = try await media()
        let writer = recording("video/mp4", "audio/mp4")
        /// Once all of it is written.
        func size() async throws -> Int64 {
            var last: Int64 = -1
            while writer.contents.bytes != last {
                last = writer.contents.bytes
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            return last
        }
        for i in [0, 1, 2, 5, 6] {
            feed(writer, low[i], buffer: 0)
            feed(writer, sound[i], buffer: 1)
        }
        let before = try await size()
        XCTAssertGreaterThan(before, 0)
        for i in [2, 1, 0, 5] {
            feed(writer, low[i], buffer: 0)
            feed(writer, sound[i], buffer: 1)
        }
        let again = try await size()
        XCTAssertEqual(again, before)
        for i in [3, 4] {
            feed(writer, low[i], buffer: 0)
            feed(writer, sound[i], buffer: 1)
        }
        let whole = try await size()
        XCTAssertGreaterThan(whole, before)
        for i in [0, 1] { feed(writer, high[i], buffer: 0) }
        let better = try await size()
        XCTAssertGreaterThan(better, whole)
        try await writer.finish()
        try await check(writer.url, pictures: Array(0..<300))
    }

    /// The user jumps ahead, then back: what was never loaded is closed up, in both tracks alike.
    func testJumps() async throws {
        let (low, _, sound) = try await media()
        let writer = recording("video/mp4", "audio/mp4")
        for i in [0, 6, 2, 3] {
            feed(writer, low[i], buffer: 0)
            feed(writer, sound[i], buffer: 1)
        }
        try await writer.finish()
        let url = writer.url
        let shown = try await Self.pictures(url)
        XCTAssertEqual(shown.map(\.number), Array(50..<150) + Array(250..<300))
        // Sound and picture keep together across the cut: pictures 50, 75, 100, 125, then 250, 275 start a second.
        let beeps = try await Self.beeps(url)
        for start in [50, 75, 100, 125, 250, 275] {
            let time = try XCTUnwrap(shown.first { $0.number == start }).time
            XCTAssertTrue(beeps.contains { abs($0 - time) < 0.1 }, "no beep at \(time) for \(start): \(beeps)")
        }
    }

    /// The page moves the segments itself: `timestampOffset`, an append window, `sequence` mode.
    func testMovedByThePage() async throws {
        let (low, _, _) = try await media()
        let moved = recording("video/mp4", name: "moved")
        for i in [0, 1, 2] { feed(moved, low[i], buffer: 0, .init(offset: 100)) }
        // The same first segment again, right after, and only up to 105 s.
        feed(moved, low[1], buffer: 0, .init(offset: 104, end: 105))
        try await moved.finish()
        try await check(moved.url, pictures: Array(0..<100) + Array(0..<25))

        let sequence = recording("video/mp4", name: "sequence")
        for i in [0, 5, 1] { feed(sequence, low[i], buffer: 0, by: 1 << 20, .init(sequence: true)) }
        try await sequence.finish()
        try await check(sequence.url, pictures: Array(200..<250) + Array(0..<50))
    }

    /// Sound that starts later stays later; a buffer that never gets anything is in nobody's way.
    func testTracksThatDoNotBeginTogether() async throws {
        let (low, _, sound) = try await media()
        let file = recording("video/mp4", "audio/mp4", "audio/mp4")
        for i in [0, 1, 2] { feed(file, low[i], buffer: 0) }
        for i in [0, 2] { feed(file, sound[i], buffer: 1) }
        let done = try await file.finish()
        XCTAssertEqual(done.seconds.rounded(), 4)
        let beeps = try await Self.beeps(file.url)
        XCTAssertEqual(try XCTUnwrap(beeps.first), 2, accuracy: 0.06)

        // Sound that comes when the picture has been in the file for long.
        let late = recording("video/mp4", "audio/mp4", name: "late")
        for i in 0..<7 { feed(late, low[i], buffer: 0) }
        for i in [0, 5, 6] { feed(late, sound[i], buffer: 1) }
        try await late.finish()
        try await check(late.url, pictures: Array(0..<300))
        let first = try await Self.beeps(late.url).first
        XCTAssertEqual(try XCTUnwrap(first), 8, accuracy: 0.06)
    }

    /// While it grows it is a film already, and what was there stays where it is when it is finished.
    func testItIsAFilmAllAlong() async throws {
        let (low, high, sound) = try await media()
        let file = recording("video/mp4", "audio/mp4"), copy = folder.appendingPathComponent("copy.mp4")
        for i in [0, 1, 2, 3] {
            feed(file, low[i], buffer: 0)
            feed(file, sound[i], buffer: 1)
        }
        let end = Date().addingTimeInterval(5)
        while file.contents.seconds < 5.9, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        let before = try Data(contentsOf: file.url)
        XCTAssertEqual(Int64(before.count), file.contents.bytes)
        XCTAssertTrue(file.contents.hasVideo)
        try before.write(to: copy)
        let shown = try await Self.pictures(copy).map(\.number)
        XCTAssertEqual(shown, Array(0..<150))
        for i in [0, 4, 5, 6] { feed(file, high[i], buffer: 0) }
        try await file.finish()
        try await check(file.url, pictures: Array(0..<300))
        XCTAssertEqual(try Data(contentsOf: file.url)[48..<before.count], before[48...])
    }

    /// The app was ended while it wrote: what is there gets its index the next time, also when that was cut short.
    func testWhatWasLeftCanBeFinished() async throws {
        let (low, _, sound) = try await media()
        let file = recording("video/mp4", "audio/mp4")
        for i in 0..<5 {
            feed(file, low[i], buffer: 0)
            feed(file, sound[i], buffer: 1)
        }
        await file.close()
        let left = folder.appendingPathComponent("left.mp4")
        try Data(contentsOf: file.url).dropLast(3000).write(to: left)
        for _ in 0..<2 {
            let done = try RecordedFile.finish(left)
            XCTAssertTrue(done.hasVideo)
            let shown = try await Self.pictures(left).map(\.number)
            XCTAssertTrue(shown == Array(0..<200) || shown == Array(0..<150), "\(shown)")
        }
        XCTAssertThrowsError(try RecordedFile.finish(folder.appendingPathComponent("none.mp4")))
    }

    func testNotRecordable() async throws {
        func failure(_ file: RecordedFile) async -> RecordedFile.Failure? {
            do { try await file.finish() } catch { return error as? RecordedFile.Failure }
            return nil
        }
        let webm = recording("video/webm", name: "webm")
        webm.append(Data([0x1a, 0x45, 0xdf, 0xa3] + [UInt8](repeating: 0x81, count: 400)), buffer: 0)
        var why = await failure(webm)
        XCTAssertEqual(why, .unsupported("video/webm"))

        let film = recording("video/mp4", name: "locked")
        var locked = try await media().low[0]
        let at = try XCTUnwrap(locked.range(of: Data("avc1".utf8), options: .backwards))
        locked.replaceSubrange(at, with: Data("encv".utf8))
        film.append(locked, buffer: 0)
        why = await failure(film)
        XCTAssertEqual(why, .protected)

        why = await failure(recording("video/mp4", name: "nothing"))
        XCTAssertEqual(why, .nothing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    // MARK: Test media

    private final class Segments: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
        var parts: [Data] = []
        func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType,
                         segmentReport: AVAssetSegmentReport?) { parts.append(data) }
    }

    private static func segments(_ input: AVAssetWriterInput, fill: (AVAssetWriter) throws -> Void) async throws -> [Data] {
        let out = Segments(), writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(value: CMTimeValue(piece), timescale: 1)
        writer.initialSegmentStartTime = .zero
        writer.delegate = out
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        try fill(writer)
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return out.parts
    }

    /// Ten squares, black or white: the picture's number in binary.
    private static func video(width: Int, height: Int) async throws -> [Data] {
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: rate * piece, AVVideoAllowFrameReorderingKey: true,
                                              AVVideoAverageBitRateKey: 400_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        return try await segments(input) { _ in
            for number in 0..<seconds * rate {
                while !input.isReadyForMoreMediaData { usleep(500) }
                var made: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &made)
                let buffer = try XCTUnwrap(made)
                CVPixelBufferLockBaseAddress(buffer, [])
                let base = CVPixelBufferGetBaseAddress(buffer)!, row = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<height {
                    let line = (base + y * row).assumingMemoryBound(to: UInt32.self)
                    for x in 0..<width { line[x] = (number >> (x * 10 / width)) & 1 == 1 ? 0xffff_ffff : 0xff00_0000 }
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(number), timescale: CMTimeScale(rate))))
            }
        }
    }

    /// A tenth of a second of tone at the start of each second.
    private static func sound() async throws -> [Data] {
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000,
        ])
        var format = AudioStreamBasicDescription(mSampleRate: 44100, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2,
                                                 mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var description: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &description)
        return try await segments(input) { _ in
            for tenth in 0..<seconds * 10 {
                while !input.isReadyForMoreMediaData { usleep(500) }
                let samples = (0..<4410).map { i in tenth % 10 == 0 ? Int16(12000 * sin(2 * .pi * 880 * Double(i) / 44100)) : 0 }
                var block: CMBlockBuffer?
                CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 8820, blockAllocator: nil, customBlockSource: nil,
                                                   offsetToData: 0, dataLength: 8820, flags: 0, blockBufferOut: &block)
                CMBlockBufferReplaceDataBytes(with: samples, blockBuffer: try XCTUnwrap(block), offsetIntoDestination: 0, dataLength: 8820)
                var buffer: CMSampleBuffer?
                CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                    allocator: nil, dataBuffer: try XCTUnwrap(block), formatDescription: try XCTUnwrap(description), sampleCount: 4410,
                    presentationTimeStamp: CMTime(value: CMTimeValue(tenth * 4410), timescale: 44100), packetDescriptions: nil, sampleBufferOut: &buffer)
                XCTAssertTrue(input.append(try XCTUnwrap(buffer)))
            }
        }
    }

    // MARK: Reading back

    private static func buffers(_ url: URL, _ type: AVMediaType, _ settings: [String: Any], _ each: (CMSampleBuffer) -> Void) async throws {
        let asset = AVURLAsset(url: url), tracks = try await asset.loadTracks(withMediaType: type)
        let track = try XCTUnwrap(tracks.first), reader = try AVAssetReader(asset: asset)
        // The composed output follows the edit list, as a player does.
        let output: AVAssetReaderOutput = type == .audio ? AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings)
                                                         : AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        while let buffer = output.copyNextSampleBuffer() { each(buffer) }
        XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
    }

    static func pictures(_ url: URL) async throws -> [(number: Int, time: Double)] {
        var out: [(number: Int, time: Double)] = []
        try await buffers(url, .video, [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]) { sample in
            guard let image = CMSampleBufferGetImageBuffer(sample) else { return }
            out.append((number(image), CMSampleBufferGetPresentationTimeStamp(sample).seconds))
        }
        return out
    }

    /// The number a picture shows.
    static func number(_ image: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let width = CVPixelBufferGetWidth(image)
        let line = CVPixelBufferGetBaseAddress(image)! + CVPixelBufferGetHeight(image) / 2 * CVPixelBufferGetBytesPerRow(image)
        return (0..<10).reduce(0) { sum, bit in
            sum | (line.load(fromByteOffset: (bit * 2 + 1) * width / 20 * 4 + 1, as: UInt8.self) > 127 ? 1 << bit : 0)
        }
    }

    /// When each tone starts.
    static func beeps(_ url: URL) async throws -> [Double] {
        var out: [Double] = [], quiet = 1.0
        try await buffers(url, .audio, [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                                        AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVSampleRateKey: 44100,
                                        AVNumberOfChannelsKey: 1]) { sample in
            guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var data = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: data.count * 2, destination: &data)
            let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            for (i, value) in data.enumerated() {
                if abs(Int(value)) > 3000 {
                    if quiet > 0.3 { out.append(start + Double(i) / 44100) }
                    quiet = 0
                } else {
                    quiet += 1 / 44100
                }
            }
        }
        return out
    }
}
