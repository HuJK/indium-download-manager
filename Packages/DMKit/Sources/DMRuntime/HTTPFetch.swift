import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Response bodies of `fetch`, kept on the Swift side until JS reads them (as text or base64),
/// so text responses never pay for a base64 round trip.
final class BodyStore: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [Int: Data] = [:]
    private var nextID = 0

    func put(_ data: Data) -> Int {
        lock.withLock {
            nextID += 1
            bodies[nextID] = data
            return nextID
        }
    }

    func take(_ id: Int) -> Data? { lock.withLock { bodies.removeValue(forKey: id) } }

    func clone(_ id: Int) -> Int? {
        lock.withLock {
            guard let data = bodies[id] else { return nil }
            nextID += 1
            bodies[nextID] = data
            return nextID
        }
    }

    func removeAll() { lock.withLock { bodies.removeAll() } }
}

/// One `fetch` call: a chain of requests on the HTTP client port. Redirects are followed here, so
/// every hop is checked against the NetworkPolicy before any byte is sent.
final class HTTPFetch: @unchecked Sendable {
    enum RedirectMode: String {
        case follow, manual, error
    }

    struct Response {
        var status: Int
        var statusText: String
        var url: URL
        var redirected: Bool
        var headers: [(String, String)]
        var body: Data
    }

    static let maxRedirects = HTTPRedirects.defaultLimit

    private let request: HTTPRequest
    private let transport: any HTTPTransport
    private let policy: NetworkPolicy
    private let maxResponseSize: Int
    private let redirectMode: RedirectMode
    private let cookieJar: CookieJar?
    private let completion: (Result<Response, Error>) -> Void

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    init(request: HTTPRequest, redirectMode: RedirectMode, transport: any HTTPTransport, policy: NetworkPolicy,
         maxResponseSize: Int, cookieJar: CookieJar? = nil, completion: @escaping (Result<Response, Error>) -> Void) {
        self.request = request
        self.redirectMode = redirectMode
        self.cookieJar = cookieJar
        self.transport = transport
        self.policy = policy
        self.maxResponseSize = maxResponseSize
        self.completion = completion
    }

    static func permissionDenied(_ url: URL?) -> JSHostError {
        .typeError("network permission denied: \(url?.host ?? url?.absoluteString ?? "")")
    }

    /// Transport failures as the TypeError `fetch` rejects with.
    static func jsError(_ error: Error, maxResponseSize: Int) -> Error {
        if let hostError = error as? JSHostError { return hostError }
        if let transportError = error as? HTTPTransportError {
            switch transportError.kind {
            case .tooLarge: return JSHostError.typeError("response is larger than \(maxResponseSize) bytes")
            case .tooManyRedirects: return JSHostError.typeError("too many redirects")
            default: return JSHostError.typeError("network error: \(transportError.message)")
            }
        }
        return JSHostError.typeError("network error: \(error.localizedDescription)")
    }

    func start() {
        let work = Task { [self] in
            let result: Result<Response, Error>
            do {
                result = .success(try await run())
            } catch {
                result = .failure(Self.jsError(error, maxResponseSize: maxResponseSize))
            }
            // A cancelled fetch reports nothing: the JS side already gave up on it.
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

    private func run() async throws -> Response {
        var current = request
        var redirects = 0
        while true {
            guard policy.allows(current.url) else { throw Self.permissionDenied(current.url) }
            // `credentials: "jar"`: the app attaches the login cookies at every hop and keeps what
            // the responses set; the plugin never sees either (plan section 9).
            if let cookieJar { current.setHeader("Cookie", await cookieJar.cookieHeader(for: current.url)) }
            current.policy = policy
            let response = try await transport.send(current)
            if let cookieJar {
                await cookieJar.store(responseHeaders: response.headers.map { ($0.name, $0.value) }, from: response.url)
            }
            if let next = HTTPRedirects.target(of: response) {
                switch redirectMode {
                case .manual:
                    break
                case .error:
                    response.body.cancel()
                    throw JSHostError.typeError("unexpected redirect to \(next.absoluteString)")
                case .follow:
                    response.body.cancel()
                    redirects += 1
                    guard redirects <= Self.maxRedirects else { throw JSHostError.typeError("too many redirects") }
                    current = HTTPRedirects.nextRequest(after: current, status: response.status, to: next)
                    continue
                }
            }
            if let expected = response.expectedLength, expected > Int64(maxResponseSize) {
                response.body.cancel()
                throw HTTPTransportError(.tooLarge, "response is larger than \(maxResponseSize) bytes")
            }
            let body = try await response.body.collect(limit: maxResponseSize)
            return Response(
                status: response.status,
                statusText: Self.reasonPhrase(response.status),
                url: response.url,
                redirected: redirects > 0,
                headers: response.headers.filter { cookieJar == nil || $0.name.lowercased() != "set-cookie" }
                    .map { ($0.name, $0.value) }.sorted { $0.0 < $1.0 },
                body: body)
        }
    }

    static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 303: return "See Other"
        case 304: return "Not Modified"
        case 307: return "Temporary Redirect"
        case 308: return "Permanent Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 410: return "Gone"
        case 412: return "Precondition Failed"
        case 416: return "Range Not Satisfiable"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return ""
        }
    }
}
