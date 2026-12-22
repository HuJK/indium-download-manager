import AVFoundation
import CoreMedia
import Foundation

/// MPEG-TS to MP4 without re-encoding (plan section 11: "TS remuxed to MP4, our own demuxer").
/// Reads H.264 (stream type 0x1B), HEVC (0x24) and AAC in ADTS (0x0F) and writes them with an
/// AVAssetWriter in passthrough. Other streams (MP3, AC-3, subtitles, ID3) are left out.
enum TransportStreamRemuxer {
    enum RemuxError: Error, LocalizedError {
        case notTransportStream
        case noSupportedStreams
        case writer(String)

        var errorDescription: String? {
            switch self {
            case .notTransportStream: return "不是 MPEG-TS 檔案"
            case .noSupportedStreams: return "TS 裡沒有能轉成 MP4 的軌（只支援 H.264、HEVC、AAC）"
            case .writer(let detail): return "寫入 MP4 失敗：\(detail)"
            }
        }
    }

    static func remux(_ input: URL, to output: URL) async throws {
        // First pass: the streams and what their format descriptions need.
        let formats = try scanFormats(input)
        guard !formats.isEmpty else { throw RemuxError.noSupportedStreams }
        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        var tracks: [UInt16: Track] = [:]
        for (pid, format) in formats.sorted(by: { $0.key < $1.key }) {
            let input = AVAssetWriterInput(mediaType: format.kind == .audio ? .audio : .video, outputSettings: nil,
                                           sourceFormatHint: format.description)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { continue }
            writer.add(input)
            tracks[pid] = Track(format: format, input: input)
        }
        guard !tracks.isEmpty, writer.startWriting() else {
            throw RemuxError.writer(writer.error?.localizedDescription ?? "無法開始寫入")
        }

        // Second pass: frames into the writer, each track as fast as the writer takes it.
        let demuxer = Demuxer(pids: Set(tracks.keys))
        let handle = try FileHandle(forReadingFrom: input)
        defer { try? handle.close() }
        var clock = Clock()
        var started = false
        var ended = false
        var pending = Data()
        while true {
            try Task.checkCancellation()
            var progressed = false
            for track in tracks.values {
                while let sample = track.ready.first, track.input.isReadyForMoreMediaData {
                    if !started {
                        // The session starts at the earliest presentation time read so far.
                        let start = tracks.values.compactMap { $0.ready.first?.pts ?? $0.firstPTS }.min() ?? sample.pts
                        writer.startSession(atSourceTime: start)
                        started = true
                    }
                    track.ready.removeFirst()
                    guard let buffer = sample.buffer(track.format.description) else { continue }
                    if !track.input.append(buffer) {
                        throw RemuxError.writer(writer.error?.localizedDescription ?? "append")
                    }
                    progressed = true
                }
            }
            if ended {
                // Tracks with nothing left let the others go on.
                for track in tracks.values where track.ready.isEmpty && !track.finished {
                    track.input.markAsFinished()
                    track.finished = true
                    progressed = true
                }
                if tracks.values.allSatisfy(\.finished) { break }
            } else if !progressed || tracks.values.contains(where: { $0.ready.isEmpty }) {
                let chunk = try handle.read(upToCount: 188 * 2048) ?? Data()
                if chunk.isEmpty {
                    for unit in demuxer.flush() { take(unit, tracks: tracks, clock: &clock) }
                    for track in tracks.values { track.close() }
                    ended = true
                } else {
                    pending.append(chunk)
                    let whole = pending.count / 188 * 188
                    for unit in try demuxer.feed(pending.prefix(whole)) { take(unit, tracks: tracks, clock: &clock) }
                    pending = Data(pending.dropFirst(whole))
                }
                progressed = true
            }
            if !progressed { try await Task.sleep(nanoseconds: 2_000_000) }
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw RemuxError.writer(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }
    }

    // MARK: Frames

    private static func take(_ unit: Demuxer.Unit, tracks: [UInt16: Track], clock: inout Clock) {
        guard let track = tracks[unit.pid], var pts = unit.pts else { return }
        var dts = unit.dts ?? pts
        clock.adjust(pid: unit.pid, pts: &pts, dts: &dts)
        switch track.format.kind {
        case .h264, .hevc:
            guard let sample = VideoSample.make(unit.data, kind: track.format.kind, pts: pts, dts: dts) else { return }
            track.add(sample)
        case .audio:
            for (i, frame) in ADTS.frames(unit.data).enumerated() {
                let offset = CMTime(value: CMTimeValue(i * 1024), timescale: CMTimeScale(track.format.sampleRate))
                let time = CMTimeAdd(CMTime(value: pts, timescale: 90000), offset)
                track.add(Sample(data: frame, pts: time, dts: time, sync: true))
            }
        }
    }

    /// 33-bit wraparound, and jumps (HLS discontinuities) folded so time keeps going forward.
    struct Clock {
        var last: [UInt16: Int64] = [:]
        var offset: Int64 = 0
        var wraps: Int64 = 0

        mutating func adjust(pid: UInt16, pts: inout Int64, dts: inout Int64) {
            let wrap: Int64 = 1 << 33
            var d = dts + wraps * wrap + offset
            var p = pts + wraps * wrap + offset
            if let previous = last[pid] {
                if previous - d > wrap / 2 { wraps += 1; d += wrap; p += wrap }
                if d < previous - 90000 || d > previous + 90000 * 10 {
                    let shift = previous + 3600 - d
                    offset += shift; d += shift; p += shift
                }
            }
            last[pid] = d
            dts = d
            pts = p
        }
    }

    struct Sample {
        var data: Data
        var pts: CMTime
        var dts: CMTime
        var sync: Bool
        var duration: CMTime = .invalid

        func buffer(_ format: CMFormatDescription) -> CMSampleBuffer? {
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
                                                     blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                     dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                     blockBufferOut: &block) == noErr, let block else { return nil }
            let copied = data.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
            }
            guard copied == noErr else { return nil }
            var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: dts)
            var size = data.count
            var buffer: CMSampleBuffer?
            guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer) == noErr,
                  let buffer else { return nil }
            if !sync, let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0 {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            return buffer
        }
    }

    /// A track's frames wait one behind, so each gets its duration from the next one's decode time.
    final class Track {
        let format: Format
        let input: AVAssetWriterInput
        var ready: [Sample] = []
        var held: Sample?
        var firstPTS: CMTime?
        var lastDuration: CMTime
        var finished = false

        init(format: Format, input: AVAssetWriterInput) {
            self.format = format
            self.input = input
            lastDuration = format.kind == .audio ? CMTime(value: 1024, timescale: CMTimeScale(format.sampleRate)) : CMTime(value: 3600, timescale: 90000)
        }

        func add(_ sample: Sample) {
            if firstPTS == nil { firstPTS = sample.pts }
            if var previous = held {
                let gap = CMTimeSubtract(sample.dts, previous.dts)
                if gap > .zero { lastDuration = gap }
                previous.duration = lastDuration
                ready.append(previous)
            }
            held = sample
        }

        func close() {
            if var last = held {
                last.duration = lastDuration
                ready.append(last)
                held = nil
            }
        }
    }

    // MARK: Formats

    struct Format {
        enum Kind { case h264, hevc, audio }
        var kind: Kind
        var description: CMFormatDescription
        var sampleRate: Int = 90000
    }

    /// Reads up to 8 MB to find each stream's parameter sets or ADTS header.
    static func scanFormats(_ input: URL) throws -> [UInt16: Format] {
        let handle = try FileHandle(forReadingFrom: input)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 188 * 44_000) ?? Data()
        guard head.count >= 188, head[head.startIndex] == 0x47 else { throw RemuxError.notTransportStream }
        let demuxer = Demuxer(pids: nil)
        var units = try demuxer.feed(head.prefix(head.count / 188 * 188))
        units += demuxer.flush()
        var formats: [UInt16: Format] = [:]
        var parameters: [UInt16: [UInt8: Data]] = [:]
        for unit in units where formats[unit.pid] == nil {
            switch demuxer.streamTypes[unit.pid] {
            case 0x1B:
                for nal in AnnexB.units(unit.data) where !nal.isEmpty {
                    let type = nal[nal.startIndex] & 0x1F
                    if type == 7 || type == 8 { parameters[unit.pid, default: [:]][type] = parameters[unit.pid]?[type] ?? nal }
                }
                if let sps = parameters[unit.pid]?[7], let pps = parameters[unit.pid]?[8],
                   let description = h264Format(sps: sps, pps: pps) {
                    formats[unit.pid] = Format(kind: .h264, description: description)
                }
            case 0x24:
                for nal in AnnexB.units(unit.data) where !nal.isEmpty {
                    let type = (nal[nal.startIndex] >> 1) & 0x3F
                    if (32...34).contains(type) { parameters[unit.pid, default: [:]][type] = parameters[unit.pid]?[type] ?? nal }
                }
                if let vps = parameters[unit.pid]?[32], let sps = parameters[unit.pid]?[33], let pps = parameters[unit.pid]?[34],
                   let description = hevcFormat([vps, sps, pps]) {
                    formats[unit.pid] = Format(kind: .hevc, description: description)
                }
            case 0x0F:
                if let header = ADTS.Header(unit.data), let description = header.formatDescription() {
                    formats[unit.pid] = Format(kind: .audio, description: description, sampleRate: header.sampleRate)
                }
            default:
                break
            }
        }
        return formats
    }

    static func h264Format(sps: Data, pps: Data) -> CMFormatDescription? {
        var description: CMFormatDescription?
        let status = sps.withUnsafeBytes { s in
            pps.withUnsafeBytes { p in
                let pointers = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                                                           parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                           nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        return status == noErr ? description : nil
    }

    static func hevcFormat(_ sets: [Data]) -> CMFormatDescription? {
        let joined = sets.reduce(Data(), +)
        var description: CMFormatDescription?
        let status = joined.withUnsafeBytes { raw -> OSStatus in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            var offset = 0
            var pointers: [UnsafePointer<UInt8>] = []
            for set in sets { pointers.append(base + offset); offset += set.count }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                                                                       parameterSetPointers: pointers, parameterSetSizes: sets.map(\.count),
                                                                       nalUnitHeaderLength: 4, extensions: nil,
                                                                       formatDescriptionOut: &description)
        }
        return status == noErr ? description : nil
    }

    // MARK: Video access units

    enum VideoSample {
        /// One PES = one access unit: Annex B start codes become 4-byte lengths; delimiters and
        /// parameter sets go (they are in the format description).
        static func make(_ data: Data, kind: Format.Kind, pts: Int64, dts: Int64) -> Sample? {
            var out = Data()
            var sync = false
            for nal in AnnexB.units(data) where !nal.isEmpty {
                let first = nal[nal.startIndex]
                if kind == .h264 {
                    let type = first & 0x1F
                    if [7, 8, 9].contains(type) { continue }
                    if type == 5 { sync = true }
                } else {
                    let type = (first >> 1) & 0x3F
                    if (32...35).contains(type) { continue }
                    if (16...23).contains(type) { sync = true }
                }
                var length = UInt32(nal.count).bigEndian
                out.append(Data(bytes: &length, count: 4))
                out.append(nal)
            }
            guard !out.isEmpty else { return nil }
            return Sample(data: out, pts: CMTime(value: pts, timescale: 90000), dts: CMTime(value: dts, timescale: 90000), sync: sync)
        }
    }

    // MARK: Demuxer

    final class Demuxer {
        struct Unit {
            var pid: UInt16
            var pts: Int64?
            var dts: Int64?
            var data: Data
        }

        /// The PIDs to keep (nil: every elementary stream).
        let wanted: Set<UInt16>?
        var pmtPIDs: Set<UInt16> = []
        var streamTypes: [UInt16: UInt8] = [:]
        private var buffers: [UInt16: Data] = [:]

        init(pids: Set<UInt16>?) { wanted = pids }

        func feed(_ data: Data) throws -> [Unit] {
            var units: [Unit] = []
            let bytes = [UInt8](data)
            var i = 0
            while i + 188 <= bytes.count {
                guard bytes[i] == 0x47 else {
                    // Lost sync: find the next packet start.
                    guard let next = bytes[(i + 1)...].firstIndex(of: 0x47) else { break }
                    i = next
                    continue
                }
                packet(bytes, i, into: &units)
                i += 188
            }
            return units
        }

        func flush() -> [Unit] {
            let units = buffers.compactMap { pid, data in Self.pes(pid, data) }
            buffers = [:]
            return units
        }

        private func packet(_ b: [UInt8], _ at: Int, into units: inout [Unit]) {
            let start = (b[at + 1] & 0x40) != 0
            let pid = (UInt16(b[at + 1] & 0x1F) << 8) | UInt16(b[at + 2])
            let adaptation = (b[at + 3] >> 4) & 0x3
            var p = at + 4
            if adaptation == 2 || adaptation == 3 { p += 1 + Int(b[at + 4]) }
            guard adaptation != 2, p < at + 188 else { return }
            let payload = b[p..<(at + 188)]
            if pid == 0 {
                if start { readPAT(Array(payload)) }
            } else if pmtPIDs.contains(pid) {
                if start { readPMT(Array(payload)) }
            } else if streamTypes[pid] != nil, wanted?.contains(pid) ?? true {
                if start {
                    if let old = buffers[pid], let unit = Self.pes(pid, old) { units.append(unit) }
                    buffers[pid] = Data(payload)
                } else if buffers[pid] != nil {
                    buffers[pid]!.append(contentsOf: payload)
                }
            }
        }

        private func readPAT(_ payload: [UInt8]) {
            guard let section = Self.section(payload) else { return }
            var i = 8
            while i + 4 <= section.count - 4 {
                let program = (UInt16(section[i]) << 8) | UInt16(section[i + 1])
                let pid = (UInt16(section[i + 2] & 0x1F) << 8) | UInt16(section[i + 3])
                if program != 0 { pmtPIDs.insert(pid) }
                i += 4
            }
        }

        private func readPMT(_ payload: [UInt8]) {
            guard let section = Self.section(payload), section.count > 12 else { return }
            let infoLength = Int((UInt16(section[10] & 0x0F) << 8) | UInt16(section[11]))
            var i = 12 + infoLength
            while i + 5 <= section.count - 4 {
                let type = section[i]
                let pid = (UInt16(section[i + 1] & 0x1F) << 8) | UInt16(section[i + 2])
                let length = Int((UInt16(section[i + 3] & 0x0F) << 8) | UInt16(section[i + 4]))
                streamTypes[pid] = type
                i += 5 + length
            }
        }

        /// A PSI section after its pointer field, cut to its length.
        private static func section(_ payload: [UInt8]) -> [UInt8]? {
            guard let pointer = payload.first else { return nil }
            let start = 1 + Int(pointer)
            guard start + 3 <= payload.count else { return nil }
            let length = Int((UInt16(payload[start + 1] & 0x0F) << 8) | UInt16(payload[start + 2]))
            let end = min(payload.count, start + 3 + length)
            return Array(payload[start..<end])
        }

        private static func pes(_ pid: UInt16, _ data: Data) -> Unit? {
            let b = [UInt8](data.prefix(19))
            guard b.count >= 9, b[0] == 0, b[1] == 0, b[2] == 1 else { return nil }
            let flags = b[7]
            let headerLength = Int(b[8])
            var pts: Int64?
            var dts: Int64?
            if flags & 0x80 != 0, b.count >= 14 { pts = timestamp(b, 9) }
            if flags & 0x40 != 0, b.count >= 19 { dts = timestamp(b, 14) }
            let start = 9 + headerLength
            guard data.count > start else { return nil }
            return Unit(pid: pid, pts: pts, dts: dts, data: Data(data.dropFirst(start)))
        }

        private static func timestamp(_ b: [UInt8], _ i: Int) -> Int64 {
            (Int64(b[i] & 0x0E) << 29) | (Int64(b[i + 1]) << 22) | (Int64(b[i + 2] & 0xFE) << 14)
                | (Int64(b[i + 3]) << 7) | (Int64(b[i + 4]) >> 1)
        }
    }

    // MARK: Annex B

    enum AnnexB {
        /// NAL units between 00 00 01 / 00 00 00 01 start codes.
        static func units(_ data: Data) -> [Data] {
            let b = [UInt8](data)
            var starts: [(code: Int, body: Int)] = []
            var i = 0
            while i + 3 <= b.count {
                if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                    let code = (i > 0 && b[i - 1] == 0) ? i - 1 : i
                    starts.append((code, i + 3))
                    i += 3
                } else {
                    i += 1
                }
            }
            var units: [Data] = []
            for (n, s) in starts.enumerated() {
                var end = n + 1 < starts.count ? starts[n + 1].code : b.count
                while end > s.body, b[end - 1] == 0 { end -= 1 }
                if end > s.body { units.append(Data(b[s.body..<end])) }
            }
            return units
        }
    }

    // MARK: ADTS

    enum ADTS {
        struct Header {
            var profile: Int
            var frequencyIndex: Int
            var channels: Int
            static let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
            var sampleRate: Int { frequencyIndex < Self.rates.count ? Self.rates[frequencyIndex] : 44100 }

            init?(_ data: Data) {
                let b = [UInt8](data.prefix(7))
                guard b.count == 7, b[0] == 0xFF, b[1] & 0xF0 == 0xF0 else { return nil }
                profile = Int(b[2] >> 6) + 1
                frequencyIndex = Int((b[2] >> 2) & 0x0F)
                channels = Int(((b[2] & 0x01) << 2) | (b[3] >> 6))
            }

            /// AAC; its magic cookie is an MPEG-4 ES descriptor (what `esds` holds) carrying the
            /// AudioSpecificConfig. A bare AudioSpecificConfig gives an MP4 whose audio AVFoundation skips.
            func formatDescription() -> CMFormatDescription? {
                var asbd = AudioStreamBasicDescription(mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatMPEG4AAC,
                                                       mFormatFlags: UInt32(profile), mBytesPerPacket: 0, mFramesPerPacket: 1024,
                                                       mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0,
                                                       mReserved: 0)
                let config = UInt16(profile) << 11 | UInt16(frequencyIndex) << 7 | UInt16(channels) << 3
                let specific: [UInt8] = [0x05, 0x02, UInt8(config >> 8), UInt8(config & 0xFF)]
                let decoder: [UInt8] = [0x04, UInt8(13 + specific.count), 0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + specific
                let sl: [UInt8] = [0x06, 0x01, 0x02]
                var cookie: [UInt8] = [0x03, UInt8(3 + decoder.count + sl.count), 0, 0, 0] + decoder + sl
                var description: CMFormatDescription?
                let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                                            magicCookieSize: cookie.count, magicCookie: &cookie, extensions: nil,
                                                            formatDescriptionOut: &description)
                return status == noErr ? description : nil
            }
        }

        /// The raw AAC frames of a PES (ADTS headers removed).
        static func frames(_ data: Data) -> [Data] {
            let b = [UInt8](data)
            var frames: [Data] = []
            var i = 0
            while i + 7 <= b.count {
                guard b[i] == 0xFF, b[i + 1] & 0xF0 == 0xF0 else { i += 1; continue }
                let protectionAbsent = b[i + 1] & 0x01 == 1
                let length = (Int(b[i + 3] & 0x03) << 11) | (Int(b[i + 4]) << 3) | (Int(b[i + 5]) >> 5)
                let header = protectionAbsent ? 7 : 9
                guard length > header, i + length <= b.count else { break }
                frames.append(Data(b[(i + header)..<(i + length)]))
                i += length
            }
            return frames
        }
    }
}
