import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `HTTPTransport` on Foundation's URLSession: the implementation for Apple platforms.
/// Redirects are refused in the session delegate so the 3xx comes back to the caller. Everything goes
/// through the session-level delegate, which FoundationNetworking honours too (it ignores the per-task
/// delegate), so this also works on Linux; other platforms use `CurlTransport` in production.
public final class URLSessionTransport: NSObject, HTTPTransport, @unchecked Sendable {
    public static let shared = URLSessionTransport()

    private final class Transfer: @unchecked Sendable {
        var head: CheckedContinuation<HTTPResponse, Error>?
        let body: BodyBuffer

        init(head: CheckedContinuation<HTTPResponse, Error>, _ task: URLSessionTask, holds: Bool) {
            self.head = head
            #if canImport(FoundationNetworking)
            // Its tasks do not go on reliably once they are suspended; nothing large comes this way there.
            body = BodyBuffer(left: { task.cancel() })
            #else
            body = BodyBuffer(hold: { if holds { $0 ? task.suspend() : task.resume() } }, left: { task.cancel() })
            #endif
        }
    }

    private var session: URLSession!
    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]
    private let holds: Bool

    /// - Parameters:
    ///   - holds: for large files: the server waits while nobody reads. The system counts that as idle time, so the reader
    ///     must come back before the request's timeout.
    ///   - configure: last-chance changes to the configuration (tests install URLProtocol stubs).
    public init(holds: Bool = false, configure: ((URLSessionConfiguration) -> Void)? = nil) {
        self.holds = holds
        super.init()
        let config = URLSessionConfiguration.ephemeral
        // Cookies travel only as explicit Cookie headers; nothing is cached.
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 6
        configure?(config)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let task = session.dataTask(with: Self.urlRequest(request))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let transfer = Transfer(head: continuation, task, holds: holds)
                lock.withLock { transfers[task.taskIdentifier] = transfer }
                task.resume()
                // Cancelled before it was in the list.
                if Task.isCancelled { cancel(task) }
            }
        } onCancel: {
            cancel(task)
        }
    }

    /// Whoever waits hears of it at once: FoundationNetworking says nothing at all of a task that is cancelled before it
    /// has connected.
    private func cancel(_ task: URLSessionTask) {
        task.cancel()
        end(task, CancellationError())
    }

    private func end(_ task: URLSessionTask, _ failure: Error?) {
        let (transfer, head) = lock.withLock { () -> (Transfer?, CheckedContinuation<HTTPResponse, Error>?) in
            let transfer = transfers.removeValue(forKey: task.taskIdentifier)
            defer { transfer?.head = nil }
            return (transfer, transfer?.head)
        }
        guard let transfer else { return }
        head?.resume(throwing: failure ?? HTTPTransportError(.invalidResponse, "no HTTP response"))
        transfer.body.finish(failure)
    }

    static func urlRequest(_ request: HTTPRequest) -> URLRequest {
        var r = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData,
                           timeoutInterval: request.timeout)
        r.httpMethod = request.method
        r.httpShouldHandleCookies = false
        for header in request.headers { r.addValue(header.value, forHTTPHeaderField: header.name) }
        r.httpBody = request.body
        return r
    }

    static func transportError(_ error: Error) -> Error {
        guard let urlError = error as? URLError else {
            return HTTPTransportError(.other, error.localizedDescription)
        }
        let kind: HTTPTransportError.Kind
        switch urlError.code {
        case .cancelled:
            return CancellationError()
        case .timedOut:
            kind = .timedOut
        case .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet,
             .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed:
            kind = .cannotConnect
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired:
            kind = .tls
        case .badServerResponse, .unsupportedURL, .badURL, .cannotParseResponse:
            kind = .invalidResponse
        #if canImport(FoundationNetworking)
        // A connection that breaks off in the middle has no name of its own there.
        case .unknown: kind = .cannotConnect
        #endif
        default:
            kind = .other
        }
        return HTTPTransportError(kind, urlError.localizedDescription)
    }

    private func transfer(_ task: URLSessionTask) -> Transfer? {
        lock.withLock { transfers[task.taskIdentifier] }
    }
}

extension URLSessionTransport: URLSessionDataDelegate {
    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let transfer = transfer(dataTask), let http = response as? HTTPURLResponse else {
            return completionHandler(.cancel)
        }
        let headers = http.allHeaderFields.compactMap { key, value -> HTTPHeader? in
            guard let name = key as? String else { return nil }
            return HTTPHeader(name, "\(value)")
        }
        let result = HTTPResponse(
            url: dataTask.originalRequest?.url ?? http.url ?? URL(string: "about:blank")!,
            status: http.statusCode, headers: headers,
            expectedLength: http.expectedContentLength >= 0 ? http.expectedContentLength : nil,
            body: HTTPBody(transfer.body, cancel: { dataTask.cancel() }))
        let head = lock.withLock { () -> CheckedContinuation<HTTPResponse, Error>? in
            defer { transfer.head = nil }
            return transfer.head
        }
        completionHandler(.allow)
        head?.resume(returning: result)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        transfer(dataTask)?.body.add(data)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        end(task, error.map(Self.transportError))
    }
}
