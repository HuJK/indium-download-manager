import Foundation

/// A file of a task, read by whoever plays it, finished or not: what is not there yet is waited for, or read from
/// where the file comes from (`TaskCoordinator.bytes`). Its engine hears what is needed next.
public struct ArrivingFile: Sendable {
    public let coordinator: TaskCoordinator
    public let task: UUID
    public let entry: UUID

    public init(_ coordinator: TaskCoordinator, task: UUID, entry: UUID) {
        self.coordinator = coordinator
        self.task = task
        self.entry = entry
    }

    @MainActor private var record: TaskEntry? { coordinator.store.task(task)?.entries.first { $0.id == entry } }

    /// Its size, once somebody knows it.
    public func size() async throws -> Int64 {
        while true {
            try Task.checkCancellation()
            guard let record = await record else { throw ArrivingFileError.stopped }
            if let size = record.knownBytes { return size }
            switch await coordinator.bytes(of: entry, in: task, at: 0) {
            case .here(let file, nil):
                if let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value { return size }
            case .stopped: throw ArrivingFileError.stopped
            default: break
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// Whether it can be read without anybody knowing its size; waits until one or the other is the case.
    public func grows() async throws -> Bool {
        while true {
            try Task.checkCancellation()
            guard let record = await record else { throw ArrivingFileError.stopped }
            if record.savedPath != nil || record.knownBytes != nil { return false }
            if await coordinator.isGrowing(entry, in: task) { return true }
            if case .stopped = await coordinator.bytes(of: entry, in: task, at: 0) { throw ArrivingFileError.stopped }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// Whether more of it can come, if there is more.
    @MainActor public var goesOn: Bool {
        if case .stopped = coordinator.bytes(of: entry, in: task, at: 1 << 60) { return false }
        return true
    }

    /// - Parameter end: so far it will read, where that is known.
    public func reader(from offset: Int64, to end: Int64? = nil) -> Reader { Reader(self, offset, end) }

    /// What it is in seconds, as its engine says.
    @MainActor public var film: FilmTimes? { coordinator.film(entry, in: task) }

    /// For whoever plays it by time: it waits at these places of the film, the newest first.
    @MainActor public func waits(at places: [Double]) { coordinator.waits(self, at: places) }

    /// Reads at any place, one after the other. Its engine does not hear where: it hears times (`waits`).
    public func places() -> GrowingFragments.Read {
        let places = Places(self)
        return { try await places.read($0, $1) }
    }

    private actor Places {
        private let file: ArrivingFile
        private var reader: Reader?
        init(_ file: ArrivingFile) { self.file = file }

        func read(_ offset: Int64, _ count: Int) async throws -> Data {
            let reader = self.reader ?? Reader(file, offset, nil, tells: false)
            // Nobody else has it meanwhile.
            self.reader = nil
            defer { self.reader = reader }
            reader.move(to: offset)
            var out = Data()
            while out.count < count, let data = try await reader.next(count - out.count) { out += data }
            return out
        }
    }

    /// Reads on from one place. Not for two at a time.
    public final class Reader: @unchecked Sendable {
        /// Read in one piece.
        private static let piece = 256 << 10
        /// So often it looks whether a download that is nearly there has come (2 seconds): it may be slow, or stuck.
        private static let patience = 10
        private let file: ArrivingFile
        private let id = UUID()
        private let end: Int64?
        private let tells: Bool
        private var isKnown = false
        public private(set) var position: Int64
        private var response: HTTPResponse?
        private var incoming: AsyncThrowingStream<Data, Error>.AsyncIterator?
        private var left = Data()
        private var handle: (url: URL, file: FileHandle)?

        fileprivate init(_ file: ArrivingFile, _ offset: Int64, _ end: Int64?, tells: Bool = true) { (self.file, position, self.end, self.tells) = (file, offset, end, tells) }

        deinit { close(finished: false) }

        /// Goes on at another place.
        public func move(to offset: Int64) {
            guard offset != position else { return }
            dropResponse()
            left = Data()
            position = offset
        }

        /// - Parameter finished: it has read enough for now, and another one may go on from here.
        public func close(finished: Bool = false) {
            response?.body.cancel()
            (response, incoming, left) = (nil, nil, Data())
            try? handle?.file.close()
            handle = nil
            guard isKnown else { return }
            isKnown = false
            Task { @MainActor [file, id, finished = finished || end.map { position >= $0 } ?? false] in file.coordinator.stopsReading(file, by: id, finished: finished) }
        }

        private func tell(waits: Bool = false) async {
            guard tells else { return }
            isKnown = true
            await file.coordinator.reads(file, at: position, by: id, waits: waits)
        }

        /// The next bytes, `most` at the most; nil at the end.
        public func next(_ most: Int = .max) async throws -> Data? {
            let most = min(most, Self.piece)
            var failures = 0, looks = 0
            while true {
                try Task.checkCancellation()
                if !left.isEmpty { return take(most) }
                let bytes = await file.coordinator.bytes(of: file.entry, in: file.task, at: position, patient: incoming == nil && looks < Self.patience)
                looks += 1
                switch bytes {
                case .here(let url, let count):
                    if response != nil { dropResponse() }
                    if count != nil { await tell() }
                    let data = try read(url, min(most, count.map { Int(clamping: $0) } ?? most))
                    position += Int64(data.count)
                    if !data.isEmpty { return data }
                    if count == nil { return nil }
                case .from(let origin):
                    await tell()
                    do {
                        if incoming == nil { try await open(origin) }
                        guard let chunk = try await incoming?.next() else {
                            dropResponse()
                            if let size = try? await file.size(), position >= size { return nil }
                            throw HTTPTransportError(.invalidResponse, L("The connection was lost"))
                        }
                        left = chunk
                        continue
                    } catch {
                        dropResponse()
                        if error is CancellationError { throw error }
                        failures += 1
                        if failures > 3 { throw error }
                    }
                case .notYet:
                    await tell(waits: true)
                case .stopped: throw ArrivingFileError.stopped
                }
                if let size = await file.record?.knownBytes, position >= size { return nil }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
        }

        private func take(_ most: Int) -> Data {
            let data = Data(left.prefix(most))
            left = Data(left.dropFirst(most))
            position += Int64(data.count)
            return data
        }

        private func dropResponse() {
            response?.body.cancel()
            (response, incoming) = (nil, nil)
        }

        private func read(_ url: URL, _ count: Int) throws -> Data {
            if handle?.url != url {
                try? handle?.file.close()
                handle = (url, try FileHandle(forReadingFrom: url))
            }
            try handle!.file.seek(toOffset: UInt64(position))
            return try handle!.file.read(upToCount: count) ?? Data()
        }

        private func open(_ origin: FileOrigin) async throws {
            var request = origin.request
            request.setHeader("Range", "bytes=\(position)-")
            let (response, _) = try await origin.transport.send(request, followingRedirects: HTTPDownloadEngine.maxRedirects)
            // A server that gives the whole file only: good at the start alone.
            guard response.status == 206 || response.status == 200 && position == 0 else {
                response.body.cancel()
                throw HTTPTransportError(.invalidResponse, "HTTP \(response.status)")
            }
            self.response = response
            incoming = response.body.makeAsyncIterator()
        }
    }
}

public enum ArrivingFileError: Error, LocalizedError {
    case stopped
    public var errorDescription: String? { L("The download has stopped") }
}
