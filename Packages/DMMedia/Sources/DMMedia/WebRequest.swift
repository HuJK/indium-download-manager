import DMCore
import Foundation
import IndiumMedia

/// One web address FFmpeg reads. It reads when it likes and the network brings what it brings, so what came early waits
/// here; when that gets much, the connection is let go, and asked for again from there on once it was read.
final class WebRequest: @unchecked Sendable {
    static let enough = 24 << 20, little = 6 << 20
    /// A server that cannot go on in the middle has to be listened to until the end.
    static let most = 256 << 20

    private let request: HTTPRequest
    private let transport: any HTTPTransport
    private let jar: (any CookieJar)?
    private let refused: @Sendable (FirewallError) -> Void

    private let condition = NSCondition()
    private var work: Task<Void, Never>?
    private var waiting = Data()
    /// Of the file: what comes next.
    private var position: Int64
    private var ended = false
    private var broken = false
    private var resting = false
    private var given: UnsafeMutablePointer<indium_media_answer>?
    private var texts: [UnsafeMutablePointer<CChar>] = []
    private var ranges = false

    init(_ request: HTTPRequest, from: Int64, transport: any HTTPTransport, jar: (any CookieJar)?, refused: @escaping @Sendable (FirewallError) -> Void) {
        self.refused = refused
        self.request = request
        self.transport = transport
        self.jar = jar
        position = from
        go()
    }

    deinit {
        given?.deallocate()
        texts.forEach { free($0) }
    }

    static func of(_ pointer: UnsafeMutableRawPointer?) -> WebRequest { Unmanaged<WebRequest>.fromOpaque(pointer!).takeUnretainedValue() }

    // MARK: FFmpeg's side

    func answer(milliseconds: Int) -> UnsafePointer<indium_media_answer>? {
        condition.withLock {
            if given == nil { _ = condition.wait(until: Date(timeIntervalSinceNow: Double(milliseconds) / 1000)) }
            return given.map { UnsafePointer($0) }
        }
    }

    /// Bytes; 0: the end, -1: it broke off, -2: nothing yet.
    func read(_ buffer: UnsafeMutableRawPointer, _ size: Int, milliseconds: Int) -> Int {
        condition.withLock {
            if waiting.isEmpty, !ended, !broken { _ = condition.wait(until: Date(timeIntervalSinceNow: Double(milliseconds) / 1000)) }
            guard !waiting.isEmpty else { return ended ? 0 : broken ? -1 : -2 }
            let count = min(size, waiting.count)
            waiting.prefix(count).withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress!, byteCount: count) }
            waiting.removeFirst(count)
            if resting, waiting.count < Self.little {
                resting = false
                go()
            }
            return count
        }
    }

    func cancel() {
        condition.withLock { work }?.cancel()
        condition.withLock { broken = true }
    }

    // MARK: The network's side

    private func go() { work = Task { [weak self] in await self?.receive() } }

    private func receive() async {
        do {
            let (response, again) = try await send()
            if !again, !answered(response) { return response.body.cancel() }
            for try await chunk in response.body {
                let goOn: Bool = condition.withLock {
                    waiting.append(chunk)
                    position += Int64(chunk.count)
                    condition.signal()
                    guard waiting.count > Self.enough, ranges else { return waiting.count < Self.most }
                    resting = true
                    return false
                }
                if !goOn {
                    response.body.cancel()
                    if !condition.withLock({ resting }) { throw MediaError(L("The server can't resume in the middle and the content is too large. Download it as a file first")) }
                    return
                }
            }
            try Task.checkCancellation()
            condition.withLock {
                ended = true
                condition.broadcast()
            }
        } catch {
            guard !(error is CancellationError) else { return }
            if let error = error as? FirewallError { refused(error) }
            answer(status: -1, size: -1, url: request.url, type: nil, message: error.localizedDescription)
            condition.withLock {
                broken = true
                condition.broadcast()
            }
        }
    }

    /// The response after redirects; whether this is a later part of what was answered already.
    private func send() async throws -> (HTTPResponse, Bool) {
        let (from, again) = condition.withLock { (position, given != nil) }
        var current = request
        if again { current.setHeader("Range", "bytes=\(from)-") }
        for _ in 0...HTTPRedirects.defaultLimit {
            if let jar { current.setHeader("Cookie", await jar.cookieHeader(for: current.url) ?? request.value(forHeader: "Cookie")) }
            guard request.policy?.allows(current.url) != false else { throw FirewallError(layer: 4, target: current.url.host ?? "") }
            let response = try await transport.send(current)
            if let jar { await jar.store(responseHeaders: response.headers.map { ($0.name, $0.value) }, from: response.url) }
            guard let next = HTTPRedirects.target(of: response) else {
                if again, response.status != 206 {
                    response.body.cancel()
                    throw HTTPTransportError(.invalidResponse, "HTTP \(response.status)")
                }
                return (response, again)
            }
            response.body.cancel()
            current = HTTPRedirects.nextRequest(after: current, status: response.status, to: next)
        }
        throw HTTPTransportError(.tooManyRedirects, L("Too many redirects"))
    }

    /// False: there is nothing to read.
    private func answered(_ response: HTTPResponse) -> Bool {
        let packed = response.value(forHeader: "content-encoding").map { !["", "identity"].contains($0.lowercased()) } ?? false
        var size: Int64 = -1
        if response.status == 206, let range = response.value(forHeader: "content-range"), let total = range.split(separator: "/").last { size = Int64(total) ?? -1 }
        if size < 0, !packed, response.status == 200 { size = response.expectedLength ?? -1 }
        let ranges = !packed && (response.status == 206 || response.value(forHeader: "accept-ranges")?.lowercased().contains("bytes") == true)
        condition.withLock { self.ranges = ranges }
        answer(status: response.status, size: size, url: response.url, type: response.value(forHeader: "content-type"), message: nil, ranges: ranges)
        return (200..<300).contains(response.status)
    }

    private func answer(status: Int, size: Int64, url: URL, type: String?, message: String?, ranges: Bool = false) {
        condition.withLock {
            guard given == nil else { return }
            func keep(_ text: String?) -> UnsafePointer<CChar>? {
                guard let text, let copy = strdup(text) else { return nil }
                texts.append(copy)
                return UnsafePointer(copy)
            }
            let made = UnsafeMutablePointer<indium_media_answer>.allocate(capacity: 1)
            made.initialize(to: indium_media_answer(status: Int32(status), size: size, ranges: ranges ? 1 : 0, url: keep(url.absoluteString), type: keep(type), message: keep(message)))
            given = made
            condition.broadcast()
        }
    }
}
