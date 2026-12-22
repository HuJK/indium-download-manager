import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Progress of one blob open: input bytes received so far, and their total when every size is known.
public struct MediaProgress: Sendable, Equatable {
    public var received: Int64
    public var expected: Int64?

    public init(received: Int64, expected: Int64?) {
        self.received = received
        self.expected = expected
    }
}

/// Host-side files of one Gopeed runtime: merge inputs and outputs, and data a plugin streams into a
/// blob. JS only sees opaque tokens. Ops (all under `media.`):
///   create {open}                       -> token          empty file
///   append {file, data(base64), open}                      add bytes
///   read {file, offset, length}         -> {data, eof}    read back (JS consumers of merge output)
///   release {file}                                         delete
///   download {url, headers, open}       -> token (async)  HTTP GET checked against the NetworkPolicy
///   merge {video, audio, format, args, open} -> token (async)   the platform's MediaMuxer, no re-encoding
final class MediaWorkspace: @unchecked Sendable {
    let directory: URL
    private let network: NetworkPolicy
    private let transport: any HTTPTransport
    private let muxer: (any MediaMuxer)?
    private let logger: PluginLogger

    private let lock = NSLock()
    private var files: [String: URL] = [:]
    private var handles: [String: FileHandle] = [:]
    private var sinks: [String: ProgressSink] = [:]

    private final class ProgressSink {
        let report: (MediaProgress) -> Void
        var received: Int64 = 0
        var sizes: [String: Int64?] = [:]

        init(report: @escaping (MediaProgress) -> Void) { self.report = report }

        var progress: MediaProgress {
            let known = sizes.values.compactMap { $0 }
            let expected: Int64? = known.count == sizes.count && !known.isEmpty ? known.reduce(0, +) : nil
            return MediaProgress(received: received, expected: expected)
        }
    }

    init(root: URL, network: NetworkPolicy, transport: any HTTPTransport, muxer: (any MediaMuxer)?,
         logger: @escaping PluginLogger) {
        directory = root.appendingPathComponent("session-\(UUID().uuidString)", isDirectory: true)
        self.network = network
        self.transport = transport
        self.muxer = muxer
        self.logger = logger
    }

    // MARK: Ownership

    /// Hands a file over to the caller: it is no longer tracked (or deleted) by the workspace.
    func take(_ token: String) -> URL? {
        lock.withLock {
            try? handles.removeValue(forKey: token)?.close()
            return files.removeValue(forKey: token)
        }
    }

    func removeAll() {
        lock.withLock {
            for handle in handles.values { try? handle.close() }
            handles.removeAll()
            files.removeAll()
            sinks.removeAll()
        }
        try? FileManager.default.removeItem(at: directory)
    }

    func setProgress(open: String, _ report: @escaping (MediaProgress) -> Void) {
        lock.withLock { sinks[open] = ProgressSink(report: report) }
    }

    func clearProgress(open: String) {
        _ = lock.withLock { sinks.removeValue(forKey: open) }
    }

    // MARK: Ops

    func install(on runtime: JSRuntimeHost) {
        runtime.registerSyncOp("media.create") { [weak self] _ in
            guard let self else { throw Self.closed }
            return .string(try self.newFile())
        }
        runtime.registerSyncOp("media.append") { [weak self] args in
            guard let self else { throw Self.closed }
            guard let token = args["file"]?.stringValue, let base64 = args["data"]?.stringValue,
                  let data = Data(base64Encoded: base64) else { throw JSHostError.typeError("media.append: bad arguments") }
            try self.append(data, to: token)
            self.addReceived(Int64(data.count), open: args["open"]?.stringValue)
            return .null
        }
        runtime.registerSyncOp("media.read") { [weak self] args in
            guard let self else { throw Self.closed }
            guard let token = args["file"]?.stringValue, let url = self.file(token) else {
                throw JSHostError.typeError("media.read: unknown file")
            }
            let offset = UInt64(max(0, args["offset"]?.intValue ?? 0))
            let length = min(max(0, args["length"]?.intValue ?? 0), 4 << 20)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: length) ?? Data()
            return ["data": .string(data.base64EncodedString()), "eof": .bool(data.count < length || length == 0)]
        }
        runtime.registerSyncOp("media.release") { [weak self] args in
            if let token = args["file"]?.stringValue, let url = self?.take(token) {
                try? FileManager.default.removeItem(at: url)
            }
            return .null
        }
        runtime.registerAsyncOp("media.download") { [weak self] args, completion in
            guard let self else {
                completion(.failure(Self.closed))
                return nil
            }
            return self.download(args, completion: completion)
        }
        runtime.registerAsyncOp("media.merge") { [weak self] args, completion in
            guard let self else {
                completion(.failure(Self.closed))
                return nil
            }
            return self.merge(args, completion: completion)
        }
    }

    private static let closed = JSHostError.typeError("the media workspace is closed")

    private func newFile() throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let token = UUID().uuidString.lowercased()
        // AVFoundation picks a parser by extension; inputs are MP4 family or fail anyway.
        let url = directory.appendingPathComponent("\(token).mp4")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw JSHostError.typeError("media: cannot create a temporary file")
        }
        lock.withLock { files[token] = url }
        return token
    }

    private func file(_ token: String) -> URL? { lock.withLock { files[token] } }

    private func append(_ data: Data, to token: String) throws {
        let handle: FileHandle = try lock.withLock {
            if let handle = handles[token] { return handle }
            guard let url = files[token] else { throw JSHostError.typeError("media: unknown file") }
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            handles[token] = handle
            return handle
        }
        try handle.write(contentsOf: data)
    }

    /// Closes the write handle so readers (AVFoundation) see every byte.
    private func finishWriting(_ token: String) {
        lock.withLock { try? handles.removeValue(forKey: token)?.close() }
    }

    private func addReceived(_ count: Int64, open: String?) {
        guard let open else { return }
        let sink: ProgressSink? = lock.withLock {
            guard let sink = sinks[open] else { return nil }
            sink.received += count
            return sink
        }
        if let sink { sink.report(lock.withLock { sink.progress }) }
    }

    private func setExpected(_ size: Int64?, for token: String, open: String?) {
        guard let open else { return }
        lock.withLock { _ = sinks[open]?.sizes.updateValue(size, forKey: token) }
    }

    // MARK: download

    private func download(_ args: JSHostValue, completion: @escaping JSAsyncCompletion) -> (() -> Void)? {
        guard let raw = args["url"]?.stringValue, let url = URL(string: raw),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            completion(.failure(JSHostError.typeError("media.download: url must be http(s)")))
            return nil
        }
        guard network.allows(url) else {
            completion(.failure(HTTPFetch.permissionDenied(url)))
            return nil
        }
        let token: String
        do { token = try newFile() } catch {
            completion(.failure(error))
            return nil
        }
        let open = args["open"]?.stringValue
        var request = HTTPRequest(url: url)
        for (name, value) in args["headers"]?.objectValue ?? [:] {
            if let value = value.stringValue { request.setHeader(name, value) }
        }
        setExpected(nil, for: token, open: open)
        let job = MediaDownload(
            request: request, transport: transport, policy: network,
            onResponse: { [weak self] size in self?.setExpected(size, for: token, open: open) },
            onData: { [weak self] data in
                guard let self else { throw Self.closed }
                try self.append(data, to: token)
                self.addReceived(Int64(data.count), open: open)
            },
            completion: { [weak self] result in
                self?.finishWriting(token)
                switch result {
                case .success:
                    completion(.success(.string(token)))
                case .failure(let error):
                    if let url = self?.take(token) { try? FileManager.default.removeItem(at: url) }
                    completion(.failure(error))
                }
            })
        job.start()
        return { job.cancel() }
    }

    // MARK: merge

    private func merge(_ args: JSHostValue, completion: @escaping JSAsyncCompletion) -> (() -> Void)? {
        guard let muxer else {
            completion(.failure(JSHostError("NotSupportedError", "ffmpeg.merge is not available on this platform")))
            return nil
        }
        guard let videoToken = args["video"]?.stringValue, let audioToken = args["audio"]?.stringValue,
              let video = file(videoToken), let audio = file(audioToken) else {
            completion(.failure(JSHostError.typeError("media.merge: unknown input file")))
            return nil
        }
        finishWriting(videoToken)
        finishWriting(audioToken)
        let options = (args["args"]?.arrayValue ?? []).compactMap(\.stringValue)
        let output: String
        do { output = try newFile() } catch {
            completion(.failure(error))
            return nil
        }
        guard let outputURL = file(output) else {
            completion(.failure(Self.closed))
            return nil
        }
        try? FileManager.default.removeItem(at: outputURL) // muxers may refuse to overwrite (AVAssetExportSession does)
        let logger = self.logger
        let work = Task { [weak self] in
            do {
                try await muxer.merge(video: video, audio: audio, output: outputURL, args: options, logger: logger)
                // Inputs are no longer needed.
                for token in [videoToken, audioToken] {
                    if let url = self?.take(token) { try? FileManager.default.removeItem(at: url) }
                }
                completion(.success(.string(output)))
            } catch {
                if let url = self?.take(output) { try? FileManager.default.removeItem(at: url) }
                completion(.failure(error))
            }
        }
        return { work.cancel() }
    }
}

/// One HTTP GET streamed to disk. Every redirect hop is checked against the NetworkPolicy first.
private final class MediaDownload: @unchecked Sendable {
    private let request: HTTPRequest
    private let transport: any HTTPTransport
    private let policy: NetworkPolicy
    private let onResponse: (Int64?) -> Void
    private let onData: (Data) throws -> Void
    private let completion: (Result<Void, Error>) -> Void

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    init(request: HTTPRequest, transport: any HTTPTransport, policy: NetworkPolicy,
         onResponse: @escaping (Int64?) -> Void, onData: @escaping (Data) throws -> Void,
         completion: @escaping (Result<Void, Error>) -> Void) {
        self.request = request
        self.transport = transport
        self.policy = policy
        self.onResponse = onResponse
        self.onData = onData
        self.completion = completion
    }

    func start() {
        let work = Task { [self] in
            let result: Result<Void, Error>
            do {
                try await run()
                result = .success(())
            } catch {
                result = .failure(error is JSHostError ? error : HTTPFetch.jsError(error, maxResponseSize: 0))
            }
            if !Task.isCancelled, !lock.withLock({ cancelled }) { completion(result) }
        }
        lock.withLock { task = work }
    }

    func cancel() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    private func run() async throws {
        let policy = self.policy
        let (response, _) = try await transport.send(request) { url in
            guard policy.allows(url) else { throw HTTPFetch.permissionDenied(url) }
        }
        if response.status >= 400 {
            response.body.cancel()
            throw JSHostError.typeError("media download failed: HTTP \(response.status)")
        }
        onResponse(response.expectedLength)
        do {
            for try await chunk in response.body { try onData(chunk) }
        } catch {
            response.body.cancel()
            throw error
        }
        try Task.checkCancellation()
    }
}
