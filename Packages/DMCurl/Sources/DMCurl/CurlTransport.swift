import CCurl
import DMCore
import Foundation

/// `HTTPTransport` on libcurl: the implementation for Android, Windows and Linux.
///
/// One thread drives a curl multi handle for every request of this transport. Requests never follow
/// redirects and never use a cookie engine; responses are decompressed (`Accept-Encoding` is set by
/// curl). Proxies come from the usual environment variables unless `Options.proxy` is set.
public final class CurlTransport: HTTPTransport, @unchecked Sendable {
    public struct Options: Sendable {
        /// Parallel connections to one host; more requests wait in curl's queue.
        public var maxConnectionsPerHost: Int
        /// Sent when the request has no User-Agent header. libcurl sends none by default, while
        /// URLSession always does; servers that reject a missing one should see the same on every
        /// platform. Apps put their own name and version here.
        public var userAgent: String?
        /// CA bundle file. nil uses libcurl's built-in default (the distribution's bundle on Linux).
        /// Android passes a file exported from the system store; Windows builds use the native store.
        public var caBundle: String?
        /// Proxy URL. nil lets libcurl read http_proxy / https_proxy / no_proxy.
        public var proxy: String?

        public init(maxConnectionsPerHost: Int = 6, userAgent: String? = CurlTransport.defaultUserAgent,
                    caBundle: String? = nil, proxy: String? = nil) {
            self.maxConnectionsPerHost = maxConnectionsPerHost
            self.userAgent = userAgent
            self.caBundle = caBundle
            self.proxy = proxy
        }
    }

    /// "Indium (libcurl/8.5.0)".
    public static let defaultUserAgent: String = {
        // curl_version() is "libcurl/8.5.0 OpenSSL/3.0.13 zlib/1.3 ..."; keep the first part.
        let first = curl_version().map { String(cString: $0) }?.split(separator: " ").first.map(String.init)
        return first.map { "Indium (\($0))" } ?? "Indium"
    }()

    private let loop: CurlLoop

    public init(options: Options = Options()) {
        loop = CurlLoop(options: options)
    }

    deinit { loop.stop() }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let transfer = CurlTransfer(request: request)
        let loop = self.loop
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard transfer.setHead(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                loop.add(transfer)
            }
        } onCancel: {
            loop.cancel(transfer)
        }
    }
}

/// One request: lives from `send` until curl reports it done (or it is cancelled).
final class CurlTransfer: @unchecked Sendable {
    let request: HTTPRequest
    let bodyStream: AsyncThrowingStream<Data, Error>
    let body: AsyncThrowingStream<Data, Error>.Continuation

    private let lock = NSLock()
    private var head: CheckedContinuation<HTTPResponse, Error>?
    private var cancelledFlag = false
    private var headDelivered = false

    // Touched only on the loop thread.
    var easy: UnsafeMutableRawPointer?
    var headerList: UnsafeMutablePointer<curl_slist>?
    let errorBuffer = UnsafeMutablePointer<CChar>.allocate(capacity: Int(CURL_ERROR_SIZE) + 1)
    var status = 0
    var headers: [HTTPHeader] = []
    /// What `HTTPBody.cancel()` calls; set before curl starts.
    var cancelHandle: (@Sendable () -> Void)?
    /// Idle timeout bookkeeping: counts only once the connection is up, so waiting in curl's
    /// per-host queue never times a request out.
    var connected = false
    var lastActivity: UInt64 = 0

    init(request: HTTPRequest) {
        self.request = request
        (bodyStream, body) = AsyncThrowingStream<Data, Error>.makeStream()
        errorBuffer.initialize(repeating: 0, count: Int(CURL_ERROR_SIZE) + 1)
    }

    deinit { errorBuffer.deallocate() }

    var cancelled: Bool { lock.withLock { cancelledFlag } }

    /// False when the transfer was cancelled before it started.
    func setHead(_ continuation: CheckedContinuation<HTTPResponse, Error>) -> Bool {
        lock.withLock {
            guard !cancelledFlag else { return false }
            head = continuation
            return true
        }
    }

    /// Returns true the first time.
    func markCancelled() -> Bool {
        lock.withLock {
            defer { cancelledFlag = true }
            return !cancelledFlag
        }
    }

    /// Delivers the response head once; later calls do nothing.
    func deliverHead(cancel: @escaping @Sendable () -> Void) {
        let continuation = lock.withLock { () -> CheckedContinuation<HTTPResponse, Error>? in
            guard !headDelivered else { return nil }
            headDelivered = true
            defer { head = nil }
            return head
        }
        guard let continuation else { return }
        let length = headers.last { $0.name == "content-length" }.flatMap { Int64($0.value) }
        continuation.resume(returning: HTTPResponse(
            url: request.url, status: status, headers: headers, expectedLength: length,
            body: HTTPBody(bodyStream, cancel: cancel)))
    }

    /// Ends the transfer: fails the head if it never came, then ends the body.
    func finish(_ error: Error?) {
        let continuation = lock.withLock { () -> CheckedContinuation<HTTPResponse, Error>? in
            defer {
                head = nil
                headDelivered = true
            }
            return headDelivered ? nil : head
        }
        continuation?.resume(throwing: error ?? HTTPTransportError(.invalidResponse, "no HTTP response"))
        if let error {
            body.finish(throwing: error)
        } else {
            body.finish()
        }
    }
}

/// The thread that runs curl's multi interface.
final class CurlLoop: @unchecked Sendable {
    private static let globalInit: Void = { _ = dm_curl_global_init() }()

    private let options: CurlTransport.Options
    private let multi: UnsafeMutableRawPointer
    private let lock = NSLock()
    private var pendingAdds: [CurlTransfer] = []
    private var pendingCancels: [CurlTransfer] = []
    private var stopping = false
    /// Running transfers by easy handle. Loop thread only.
    private var active: [UnsafeMutableRawPointer: CurlTransfer] = [:]

    init(options: CurlTransport.Options) {
        _ = Self.globalInit
        self.options = options
        multi = curl_multi_init()
        _ = dm_curl_multi_setopt_long(multi, CURLMOPT_MAX_HOST_CONNECTIONS, options.maxConnectionsPerHost)
        let thread = Thread { [self] in run() }
        thread.name = "DMCurl"
        thread.start()
    }

    func add(_ transfer: CurlTransfer) {
        lock.withLock { pendingAdds.append(transfer) }
        curl_multi_wakeup(multi)
    }

    func cancel(_ transfer: CurlTransfer) {
        guard transfer.markCancelled() else { return }
        lock.withLock { pendingCancels.append(transfer) }
        curl_multi_wakeup(multi)
    }

    func stop() {
        lock.withLock { stopping = true }
        curl_multi_wakeup(multi)
    }

    // MARK: Loop thread

    private func run() {
        while true {
            let (adds, cancels, stop) = lock.withLock { () -> ([CurlTransfer], [CurlTransfer], Bool) in
                defer {
                    pendingAdds.removeAll()
                    pendingCancels.removeAll()
                }
                return (pendingAdds, pendingCancels, stopping)
            }
            if stop { break }
            for transfer in adds { start(transfer) }
            for transfer in cancels {
                // Not started yet (it is in `adds` of a later round) or already done: `complete`
                // only acts on a running transfer, `finish` is idempotent.
                complete(transfer, error: CancellationError())
                transfer.finish(CancellationError())
            }
            var running: Int32 = 0
            curl_multi_perform(multi, &running)
            var queued: Int32 = 0
            while let message = curl_multi_info_read(multi, &queued) {
                guard message.pointee.msg == CURLMSG_DONE, let easy = message.pointee.easy_handle,
                      let transfer = active[easy], transfer.easy == easy else { continue }
                let code = message.pointee.data.result
                complete(transfer, error: code == CURLE_OK ? nil : error(code, transfer))
            }
            checkIdle()
            curl_multi_poll(multi, nil, 0, 250, nil)
        }
        for transfer in Array(active.values) { complete(transfer, error: CancellationError()) }
        curl_multi_cleanup(multi)
    }

    private func checkIdle() {
        let now = DispatchTime.now().uptimeNanoseconds
        for transfer in Array(active.values) where transfer.connected {
            let limit = UInt64(max(transfer.request.timeout, 0.25) * 1_000_000_000)
            if now > transfer.lastActivity, now - transfer.lastActivity > limit {
                let seconds = Int(transfer.request.timeout.rounded())
                complete(transfer, error: HTTPTransportError(.timedOut, "no data received for \(seconds) seconds"))
            }
        }
    }

    private func start(_ transfer: CurlTransfer) {
        if transfer.cancelled {
            transfer.finish(CancellationError())
            return
        }
        guard let easy = curl_easy_init() else {
            transfer.finish(HTTPTransportError(.other, "curl_easy_init failed"))
            return
        }
        transfer.easy = easy
        configure(easy, for: transfer)
        active[easy] = transfer
        curl_multi_add_handle(multi, easy)
    }

    /// Ends a running transfer; does nothing for one that is not running. curl reuses freed easy
    /// handles, so the lookup checks identity, and `easy` is cleared once the handle is gone.
    private func complete(_ transfer: CurlTransfer, error: Error?) {
        guard let easy = transfer.easy, active[easy] === transfer else { return }
        active.removeValue(forKey: easy)
        transfer.easy = nil
        if error == nil { transfer.deliverHead(cancel: cancelAction(transfer)) }
        curl_multi_remove_handle(multi, easy)
        curl_easy_cleanup(easy)
        curl_slist_free_all(transfer.headerList)
        transfer.headerList = nil
        Unmanaged.passUnretained(transfer).release()
        transfer.finish(transfer.cancelled ? CancellationError() : error)
    }

    private func cancelAction(_ transfer: CurlTransfer) -> @Sendable () -> Void {
        { [weak self, weak transfer] in
            guard let self, let transfer else { return }
            self.cancel(transfer)
        }
    }

    private func configure(_ easy: UnsafeMutableRawPointer, for transfer: CurlTransfer) {
        let request = transfer.request
        func set(_ option: CURLoption, _ value: Int) { _ = dm_curl_setopt_long(easy, option, value) }
        func set(_ option: CURLoption, _ value: String) { _ = value.withCString { dm_curl_setopt_ptr(easy, option, $0) } }

        set(CURLOPT_URL, request.url.absoluteString)
        set(CURLOPT_NOSIGNAL, 1)
        set(CURLOPT_FOLLOWLOCATION, 0)
        set(CURLOPT_SUPPRESS_CONNECT_HEADERS, 1)
        set(CURLOPT_ACCEPT_ENCODING, "")
        // An idle timeout like URLRequest.timeoutInterval: curl limits connecting, and the loop
        // fails a connected transfer that receives nothing for `timeout` seconds (`checkIdle`).
        set(CURLOPT_CONNECTTIMEOUT, max(1, Int(request.timeout.rounded(.up))))
        _ = dm_curl_setopt_ptr(easy, CURLOPT_ERRORBUFFER, transfer.errorBuffer)
        if let caBundle = options.caBundle { set(CURLOPT_CAINFO, caBundle) }
        if let proxy = options.proxy { set(CURLOPT_PROXY, proxy) }

        let method = request.method.uppercased()
        switch (method, request.body) {
        case ("GET", nil):
            set(CURLOPT_HTTPGET, 1)
        case ("HEAD", _):
            set(CURLOPT_NOBODY, 1)
        default:
            if method != "POST" { set(CURLOPT_CUSTOMREQUEST, method) }
            if request.body != nil || method == "POST" {
                let body = request.body ?? Data()
                _ = dm_curl_setopt_off(easy, CURLOPT_POSTFIELDSIZE_LARGE, curl_off_t(body.count))
                if body.isEmpty {
                    set(CURLOPT_COPYPOSTFIELDS, "")
                } else {
                    _ = body.withUnsafeBytes { raw in dm_curl_setopt_ptr(easy, CURLOPT_COPYPOSTFIELDS, raw.baseAddress) }
                }
            }
        }

        var list: UnsafeMutablePointer<curl_slist>?
        for header in request.headers {
            // "Name;" sends a header with an empty value; "Name:" would remove it.
            let line = header.value.isEmpty ? "\(header.name);" : "\(header.name): \(header.value)"
            list = curl_slist_append(list, line)
        }
        if request.value(forHeader: "Expect") == nil { list = curl_slist_append(list, "Expect:") }
        if request.value(forHeader: "User-Agent") == nil, let userAgent = options.userAgent {
            set(CURLOPT_USERAGENT, userAgent)
        }
        transfer.headerList = list
        if let list { _ = dm_curl_setopt_ptr(easy, CURLOPT_HTTPHEADER, list) }

        let context = Unmanaged.passRetained(transfer).toOpaque()
        _ = dm_curl_setopt_ptr(easy, CURLOPT_WRITEDATA, context)
        _ = dm_curl_setopt_ptr(easy, CURLOPT_HEADERDATA, context)
        let cancel = cancelAction(transfer)
        transfer.cancelHandle = cancel
        // The reader's task was cancelled, or the response was dropped: stop the transfer.
        transfer.body.onTermination = { termination in
            if case .cancelled = termination { cancel() }
        }
        let hasPrereq = dm_curl_setopt_prereq(easy, { context, _, _, _, _ in
            let transfer = Unmanaged<CurlTransfer>.fromOpaque(context!).takeUnretainedValue()
            transfer.connected = true
            transfer.lastActivity = DispatchTime.now().uptimeNanoseconds
            return 0 // CURL_PREREQFUNC_OK
        }, context) != 0
        // Without the callback (old libcurl) the clock starts at once; queued requests may time out.
        if !hasPrereq {
            transfer.connected = true
            transfer.lastActivity = DispatchTime.now().uptimeNanoseconds
        }
        _ = dm_curl_setopt_write_function(easy) { pointer, size, count, context in
            let transfer = Unmanaged<CurlTransfer>.fromOpaque(context!).takeUnretainedValue()
            let length = size * count
            if transfer.cancelled { return 0 }
            transfer.lastActivity = DispatchTime.now().uptimeNanoseconds
            transfer.deliverHead(cancel: transfer.cancelHandle ?? {})
            if length > 0, let pointer { transfer.body.yield(Data(bytes: pointer, count: length)) }
            return length
        }
        _ = dm_curl_setopt_header_function(easy) { pointer, size, count, context in
            let transfer = Unmanaged<CurlTransfer>.fromOpaque(context!).takeUnretainedValue()
            let length = size * count
            transfer.lastActivity = DispatchTime.now().uptimeNanoseconds
            guard let pointer else { return length }
            let line = String(decoding: UnsafeRawBufferPointer(start: pointer, count: length), as: UTF8.self)
                .trimmingCharacters(in: .newlines)
            if line.hasPrefix("HTTP/") {
                // A new response head (after 100 Continue, or the real one).
                let parts = line.split(separator: " ")
                transfer.status = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
                transfer.headers = []
            } else if line.isEmpty {
                if transfer.status >= 200 { transfer.deliverHead(cancel: transfer.cancelHandle ?? {}) }
            } else if let colon = line.firstIndex(of: ":") {
                transfer.headers.append(HTTPHeader(
                    line[..<colon].trimmingCharacters(in: .whitespaces).lowercased(),
                    line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
            }
            return length
        }
    }

    private func error(_ code: CURLcode, _ transfer: CurlTransfer) -> Error {
        if transfer.cancelled { return CancellationError() }
        let detail = String(cString: transfer.errorBuffer)
        let message = detail.isEmpty ? String(cString: curl_easy_strerror(code)) : detail
        let kind: HTTPTransportError.Kind
        switch code {
        case CURLE_OPERATION_TIMEDOUT:
            kind = .timedOut
        case CURLE_COULDNT_RESOLVE_HOST, CURLE_COULDNT_RESOLVE_PROXY, CURLE_COULDNT_CONNECT, CURLE_SEND_ERROR,
             CURLE_RECV_ERROR, CURLE_GOT_NOTHING:
            kind = .cannotConnect
        case CURLE_SSL_CONNECT_ERROR, CURLE_PEER_FAILED_VERIFICATION, CURLE_SSL_CERTPROBLEM, CURLE_SSL_CIPHER,
             CURLE_SSL_CACERT_BADFILE, CURLE_SSL_ISSUER_ERROR, CURLE_SSL_PINNEDPUBKEYNOTMATCH:
            kind = .tls
        case CURLE_UNSUPPORTED_PROTOCOL, CURLE_URL_MALFORMAT, CURLE_WEIRD_SERVER_REPLY, CURLE_BAD_CONTENT_ENCODING:
            kind = .invalidResponse
        default:
            kind = .other
        }
        return HTTPTransportError(kind, message)
    }
}
