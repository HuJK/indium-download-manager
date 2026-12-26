import CCurl
import DMCore
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#elseif canImport(WinSDK)
import WinSDK
#endif

/// `HTTPTransport` on libcurl: the HTTP client of Android, Windows and Linux, and on Apple platforms the one for
/// requests with `ConnectionOptions`.
///
/// One thread drives a curl multi handle for the requests of this transport, another for those with some browser's
/// fingerprint: connections made as one browser are never used as another. Requests never follow redirects and never
/// use a cookie engine; responses are decompressed (`Accept-Encoding` is set by curl). Every connection is asked about
/// with its address before it is made (`Options.connects`).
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
        /// The system's proxy for an address, for requests that name none; "" is none. Nil, or an answer of nil, lets
        /// libcurl read http_proxy / https_proxy / no_proxy.
        public var systemProxy: (@Sendable (URL) -> String?)?
        /// Whether a connection to this address may be made, for this name, under the request's rules.
        public var connects: @Sendable (IPAddress, UInt16, String, NetworkPolicy?) -> Bool
        /// Uses connections again. Without it each request makes its own, so each is asked about its address.
        public var reusesConnections: Bool

        public init(maxConnectionsPerHost: Int = 6, userAgent: String? = CurlTransport.defaultUserAgent,
                    caBundle: String? = nil, systemProxy: (@Sendable (URL) -> String?)? = nil, reusesConnections: Bool = true,
                    connects: @escaping @Sendable (IPAddress, UInt16, String, NetworkPolicy?) -> Bool = {
                        Firewall.shared.allows($0, port: $1, name: $2, within: $3)
                    }) {
            self.maxConnectionsPerHost = maxConnectionsPerHost
            self.userAgent = userAgent
            self.caBundle = caBundle
            self.systemProxy = systemProxy
            self.reusesConnections = reusesConnections
            self.connects = connects
        }
    }

    /// "Indium (libcurl/8.5.0)".
    public static let defaultUserAgent: String = {
        // curl_version() is "libcurl/8.5.0 OpenSSL/3.0.13 zlib/1.3 ..."; keep the first part.
        let first = curl_version().map { String(cString: $0) }?.split(separator: " ").first.map(String.init)
        return first.map { "Indium (\($0))" } ?? "Indium"
    }()

    private let options: Options
    private let lock = NSLock()
    /// By fingerprint; "" is none.
    private var loops: [String: CurlLoop] = [:]
    /// `suspensions` when `loops` were made.
    private var made: Int

    /// How often the app came back from a suspension (`forgetConnections`).
    nonisolated(unsafe) private static var suspensions = 0
    private static let suspensionsLock = NSLock()

    public init(options: Options = Options()) {
        self.options = options
        made = Self.suspensionsLock.withLock { Self.suspensions }
    }

    /// The app was suspended, and iOS may have taken back the connections kept for reuse. What every transport sends
    /// from now on goes through loops of its own, with new connections; the old loops end once their transfers are
    /// done, and close what they kept. Nothing running is cut.
    public static func forgetConnections() {
        suspensionsLock.withLock { suspensions += 1 }
    }

    /// Answers that are still read come to their end.
    deinit { loops.values.forEach { $0.retire() } }

    /// For `builtin/libcurl` and `fetch`: behind the firewall. While rules look at addresses, connections are made
    /// straight, one per request, to addresses they allow.
    public static func guarded(_ options: Options = Options()) -> FirewallTransport {
        var alone = options
        alone.systemProxy = { _ in "" }
        alone.reusesConnections = false
        return FirewallTransport(CurlTransport(options: options), byAddress: CurlTransport(options: alone))
    }

    /// The newest version this libcurl knows of each browser; anything else is a version by its own name.
    static func target(of fingerprint: String) -> String {
        ["chrome": "chrome154", "safari": "safari270", "firefox": "firefox160", "edge": "edge101"][fingerprint.lowercased()] ?? fingerprint.lowercased()
    }

    /// Entered: the caller hands it a transfer, or not, and leaves.
    private func loop(for fingerprint: String?) -> CurlLoop {
        lock.withLock {
            let now = Self.suspensionsLock.withLock { Self.suspensions }
            if now != made {
                made = now
                loops.values.forEach { $0.retire() }
                loops = [:]
            }
            let key = fingerprint.map(Self.target(of:)) ?? ""
            let loop = loops[key] ?? CurlLoop(options: options)
            loops[key] = loop
            loop.enter()
            return loop
        }
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let transfer = CurlTransfer(request: request, connects: options.connects)
        let loop = loop(for: request.connection?.fingerprint)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                defer { loop.leave() }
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
    let body: BodyBuffer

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
    /// What its reader can do to it; set before curl starts.
    final class Handles: @unchecked Sendable {
        var cancel, goOn: (@Sendable () -> Void)?
    }
    let handles: Handles
    /// curl keeps what comes until the reader has room for it.
    var isHeld = false
    /// Idle timeout bookkeeping: counts only once the connection is up, so waiting in curl's
    /// per-host queue never times a request out.
    var connected = false
    var lastActivity: UInt64 = 0

    /// Set when the firewall refused an address; what the request fails with if no other address worked.
    var refused: FirewallError?

    private let connects: @Sendable (IPAddress, UInt16, String, NetworkPolicy?) -> Bool

    init(request: HTTPRequest, connects: @escaping @Sendable (IPAddress, UInt16, String, NetworkPolicy?) -> Bool) {
        self.connects = connects
        self.request = request
        let handles = Handles()
        self.handles = handles
        body = BodyBuffer(hold: { if !$0 { handles.goOn?() } }, left: { handles.cancel?() })
        errorBuffer.initialize(repeating: 0, count: Int(CURL_ERROR_SIZE) + 1)
    }

    deinit { errorBuffer.deallocate() }

    /// curl's CURL_SOCKET_BAD.
    #if os(Windows)
    static let noSocket = INVALID_SOCKET
    #else
    static let noSocket: curl_socket_t = -1
    #endif

    /// A socket for this address, unless the firewall refuses it. A proxy is asked about by its own name.
    func open(_ address: UnsafePointer<curl_sockaddr>) -> curl_socket_t {
        let family = address.pointee.family
        // Read where it is: the address goes on past the field's type.
        let start = UnsafeRawPointer(address) + MemoryLayout<curl_sockaddr>.offset(of: \.addr)!
        let place: (IPAddress, UInt16)? = switch family {
        case AF_INET: start.loadUnaligned(as: sockaddr_in.self).place
        case AF_INET6: start.loadUnaligned(as: sockaddr_in6.self).place
        default: nil
        }
        // No local sockets: a name is all they have.
        guard let place else { return Self.noSocket }
        let name = request.connection?.proxyEndpoint?.host ?? request.url.host ?? ""
        guard connects(place.0, place.1, name, request.policy) else {
            refused = FirewallError(layer: 3, target: "\(name):\(place.1)")
            return Self.noSocket
        }
        return socket(family, address.pointee.socktype, address.pointee.protocol)
    }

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
            body: HTTPBody(body, cancel: cancel)))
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
        body.finish(error)
    }
}

private extension sockaddr_in {
    var place: (IPAddress, UInt16)? { IPAddress(bytes: withUnsafeBytes(of: sin_addr) { Array($0) }).map { ($0, UInt16(bigEndian: sin_port)) } }
}

private extension sockaddr_in6 {
    var place: (IPAddress, UInt16)? { IPAddress(bytes: withUnsafeBytes(of: sin6_addr) { Array($0) }).map { ($0, UInt16(bigEndian: sin6_port)) } }
}

/// The thread that runs curl's multi interface.
final class CurlLoop: @unchecked Sendable {
    private static let globalInit: Void = { _ = dm_curl_global_init() }()

    private let options: CurlTransport.Options
    private let multi: UnsafeMutableRawPointer
    private let lock = NSLock()
    private var pendingAdds: [CurlTransfer] = []
    private var pendingCancels: [CurlTransfer] = []
    /// Held ones whose reader has room again.
    private var pendingRests: [CurlTransfer] = []
    /// Sends that took this loop and have not handed it their transfer yet.
    private var users = 0
    /// No new sends come: the loop ends once it runs nothing, and closes the connections it kept.
    private var retiring = false
    /// `multi` is gone.
    private var closed = false
    /// Running transfers by easy handle. Loop thread only.
    private var active: [UnsafeMutableRawPointer: CurlTransfer] = [:]

    init(options: CurlTransport.Options) {
        _ = Self.globalInit
        self.options = options
        multi = curl_multi_init()
        _ = dm_curl_multi_setopt_long(multi, CURLMOPT_MAX_HOST_CONNECTIONS, CLong(options.maxConnectionsPerHost))
        let thread = Thread { [self] in run() }
        thread.name = "DMCurl"
        thread.start()
    }

    func add(_ transfer: CurlTransfer) {
        lock.withLock {
            pendingAdds.append(transfer)
            wake()
        }
    }

    func cancel(_ transfer: CurlTransfer) {
        guard transfer.markCancelled() else { return }
        // A closed loop ran everything it was given to the end.
        lock.withLock {
            pendingCancels.append(transfer)
            wake()
        }
    }

    func goOn(_ transfer: CurlTransfer) {
        lock.withLock {
            pendingRests.append(transfer)
            wake()
        }
    }

    func enter() { lock.withLock { users += 1 } }

    func leave() {
        lock.withLock {
            users -= 1
            wake()
        }
    }

    func retire() {
        lock.withLock {
            retiring = true
            wake()
        }
    }

    /// Under `lock`.
    private func wake() {
        if !closed { curl_multi_wakeup(multi) }
    }

    // MARK: Loop thread

    private func run() {
        while true {
            let (adds, cancels, rests) = lock.withLock { () -> ([CurlTransfer], [CurlTransfer], [CurlTransfer]) in
                defer {
                    pendingAdds.removeAll()
                    pendingCancels.removeAll()
                    pendingRests.removeAll()
                }
                return (pendingAdds, pendingCancels, pendingRests)
            }
            for transfer in adds { start(transfer) }
            for transfer in cancels {
                // Not started yet (it is in `adds` of a later round) or already done: `complete`
                // only acts on a running transfer, `finish` is idempotent.
                complete(transfer, error: CancellationError())
                transfer.finish(CancellationError())
            }
            for transfer in rests where transfer.isHeld {
                guard let easy = transfer.easy, active[easy] === transfer else { continue }
                (transfer.isHeld, transfer.lastActivity) = (false, DispatchTime.now().uptimeNanoseconds)
                curl_easy_pause(easy, CURLPAUSE_CONT)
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
            // Nothing can come any more: users only take a loop before it retires.
            let idle = active.isEmpty
            if lock.withLock({ idle && retiring && users == 0 && pendingAdds.isEmpty }) { break }
            curl_multi_poll(multi, nil, 0, 250, nil)
        }
        lock.withLock {
            closed = true
            curl_multi_cleanup(multi)
        }
    }

    private func checkIdle() {
        let now = DispatchTime.now().uptimeNanoseconds
        for transfer in Array(active.values) where transfer.connected && !transfer.isHeld {
            let limit = UInt64(max(transfer.request.timeout, 0.25) * 1_000_000_000)
            if now > transfer.lastActivity, now - transfer.lastActivity > limit {
                let seconds = Int(transfer.request.timeout.rounded())
                complete(transfer, error: HTTPTransportError(.timedOut, "no data received for \(seconds) seconds"))
            }
        }
    }

    #if os(Linux)
    /// The system's certificates, where the libcurl we brought looks for none: Debian's and Arch's place, Fedora's, SUSE's, Alpine's.
    private static let systemBundle = ["/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/ca-bundle.pem", "/etc/ssl/cert.pem"]
        .first { FileManager.default.fileExists(atPath: $0) }
    #else
    private static let systemBundle: String? = nil
    #endif

    private func start(_ transfer: CurlTransfer) {
        if transfer.cancelled {
            transfer.finish(CancellationError())
            return
        }
        guard let easy = curl_easy_init() else {
            transfer.finish(HTTPTransportError(.other, "curl_easy_init failed"))
            return
        }
        if let fingerprint = transfer.request.connection?.fingerprint {
            let code = dm_curl_impersonate(easy, CurlTransport.target(of: fingerprint))
            guard code == CURLE_OK else {
                curl_easy_cleanup(easy)
                transfer.finish(HTTPTransportError(.other, code == CURLE_NOT_BUILT_IN ? L("This version can't pose as a browser") : L("There is no fingerprint \"\(fingerprint)\"")))
                return
            }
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
        func set(_ option: CURLoption, _ value: Int) { _ = dm_curl_setopt_long(easy, option, CLong(value)) }
        func set(_ option: CURLoption, _ value: String) { _ = value.withCString { dm_curl_setopt_ptr(easy, option, $0) } }

        set(CURLOPT_URL, request.url.absoluteString)
        set(CURLOPT_NOSIGNAL, 1)
        set(CURLOPT_FOLLOWLOCATION, 0)
        set(CURLOPT_SUPPRESS_CONNECT_HEADERS, 1)
        // A browser's own list, which its fingerprint brings, is what is sent then; this has the answers unpacked.
        set(CURLOPT_ACCEPT_ENCODING, "")
        // An idle timeout like URLRequest.timeoutInterval: curl limits connecting, and the loop
        // fails a connected transfer that receives nothing for `timeout` seconds (`checkIdle`).
        set(CURLOPT_CONNECTTIMEOUT, max(1, Int(request.timeout.rounded(.up))))
        _ = dm_curl_setopt_ptr(easy, CURLOPT_ERRORBUFFER, transfer.errorBuffer)
        if let caBundle = options.caBundle ?? Self.systemBundle { set(CURLOPT_CAINFO, caBundle) } else { _ = dm_curl_use_system_trust(easy) }
        let connection = request.connection ?? ConnectionOptions()
        switch connection.proxy {
        case ConnectionOptions.noProxy?: set(CURLOPT_PROXY, "")
        case let proxy?: set(CURLOPT_PROXY, proxy)
        case nil: if let proxy = options.systemProxy?(request.url) { set(CURLOPT_PROXY, proxy) }
        }
        if let key = request.onlyKey { set(CURLOPT_PINNEDPUBLICKEY, "sha256//" + key.base64EncodedString()) }
        if connection.skipVerify || request.onlyKey != nil {
            set(CURLOPT_SSL_VERIFYPEER, 0)
            set(CURLOPT_SSL_VERIFYHOST, 0)
        }
        if !options.reusesConnections {
            set(CURLOPT_FRESH_CONNECT, 1)
            set(CURLOPT_FORBID_REUSE, 1)
        }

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
        if request.value(forHeader: "User-Agent") == nil, request.connection?.fingerprint == nil, let userAgent = options.userAgent {
            set(CURLOPT_USERAGENT, userAgent)
        }
        transfer.headerList = list
        if let list { _ = dm_curl_setopt_ptr(easy, CURLOPT_HTTPHEADER, list) }

        let context = Unmanaged.passRetained(transfer).toOpaque()
        _ = dm_curl_setopt_ptr(easy, CURLOPT_WRITEDATA, context)
        _ = dm_curl_setopt_ptr(easy, CURLOPT_HEADERDATA, context)
        _ = dm_curl_setopt_opensocket(easy, { context, _, address in
            guard let context, let address else { return CurlTransfer.noSocket }
            return Unmanaged<CurlTransfer>.fromOpaque(context).takeUnretainedValue().open(address)
        }, context)
        transfer.handles.cancel = cancelAction(transfer)
        transfer.handles.goOn = { [weak self, weak transfer] in transfer.map { self?.goOn($0) } }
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
            transfer.deliverHead(cancel: transfer.handles.cancel ?? {})
            if transfer.body.isFull {
                transfer.isHeld = true
                return Int(CURL_WRITEFUNC_PAUSE)
            }
            if length > 0, let pointer { transfer.body.add(Data(bytes: pointer, count: length)) }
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
                if transfer.status >= 200 { transfer.deliverHead(cancel: transfer.handles.cancel ?? {}) }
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
        if code == CURLE_COULDNT_CONNECT, let refused = transfer.refused { return refused }
        let detail = String(cString: transfer.errorBuffer)
        let message = detail.isEmpty ? String(cString: curl_easy_strerror(code)) : detail
        let kind: HTTPTransportError.Kind
        switch code {
        case CURLE_OPERATION_TIMEDOUT:
            kind = .timedOut
        case CURLE_COULDNT_RESOLVE_HOST, CURLE_COULDNT_RESOLVE_PROXY, CURLE_COULDNT_CONNECT, CURLE_SEND_ERROR,
             CURLE_RECV_ERROR, CURLE_GOT_NOTHING, CURLE_PARTIAL_FILE, CURLE_HTTP2, CURLE_HTTP2_STREAM, CURLE_HTTP3, CURLE_QUIC_CONNECT_ERROR:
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
