import DMApple
import DMCore
import DMSniff
import DMWeb
import Foundation
import Security

/// `GM_xmlhttpRequest` made by the app: the host browser's cookies (unless `anonymous`), redirects
/// only to hosts the script may reach, cookies the site sets go back to the host browser. With
/// `events`, the response's head and progress go to the script while it comes; with `stream`, the
/// body too, in pieces, and the end is an event after the last piece (the call's own reply comes
/// on another path and may arrive first).
enum UserscriptFetch {
    @MainActor
    static func perform(_ job: ScriptFetch) async -> String {
        let (request, url, profile, policy, network, pageHost, events) = (job.request, job.url, job.profile, job.policy, job.network, job.pageHost, job.events)
        let anonymous = request.anonymous == true
        let configuration = URLSessionConfiguration.ephemeral
        var ownProxy: (any LocalProxy)?
        switch job.route {
        case .direct: break
        case let .proxy(way, proxy):
            configuration.proxyConfigurations = way.configurations
            ownProxy = proxy
        case .unavailable:
            return encode(["error": "error", "message": L("The local proxy isn't running. Try again later")])
        }
        // Said here because the direct way does not ask, and loopback never goes through a proxy.
        if case .refuse(let error) = Firewall.shared.screen(url, within: policy) {
            return encode(["error": "error", "message": error.localizedDescription])
        }
        let cookies = anonymous ? [] : await profile.cookies()
        guard let urlRequest = request.urlRequest(cookieHeader: BrowserRequest.cookieHeader(for: url, from: cookies)) else {
            return encode(["error": "error", "message": L("GM_xmlhttpRequest: bad URL")])
        }
        let redirects = RedirectGuard(mode: request.redirect ?? "follow", policy: policy, network: network, pageHost: pageHost,
                                      cookies: cookies, anonymous: anonymous,
                                      scriptCookie: request.headers?.keys.contains { $0.lowercased() == "cookie" } == true,
                                      origin: url)
        let stream = request.stream == true
        let id = request.id
        let transfer = Transfer(redirects: redirects, keepBody: !stream, limit: UserscriptRules.maxResponseBytes)
        transfer.proxy = ownProxy
        if let events {
            // Delivered in order on the main queue; the end below is queued after them.
            transfer.onHead = { http, finalURL in
                let head: [String: Any] = ["type": "xhr", "id": id, "phase": "head", "status": http.statusCode,
                                           "statusText": UserscriptRules.statusText(http.statusCode),
                                           "finalUrl": finalURL.absoluteString, "headers": UserscriptRequest.headerText(http)]
                DispatchQueue.main.async { MainActor.assumeIsolated { events(head) } }
            }
            transfer.onProgress = { loaded, total, chunk in
                var progress: [String: Any] = ["type": "xhr", "id": id, "phase": "progress", "loaded": loaded, "total": total]
                if stream, let chunk { progress["chunk"] = chunk.base64EncodedString() }
                DispatchQueue.main.async { MainActor.assumeIsolated { events(progress) } }
            }
            transfer.streaming = stream
        }
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: urlRequest)
        task.delegate = transfer
        let (data, response, failure) = await withTaskCancellationHandler {
            await transfer.run(task)
        } onCancel: {
            task.cancel()
        }

        func finish(_ object: [String: Any]) -> String {
            if stream, let events, transfer.sentHead {
                var end = object
                end["type"] = "xhr"; end["id"] = id; end["phase"] = "end"
                events(end)
                return encode(["stream": true])
            }
            return encode(object)
        }
        if let blocked = redirects.blocked {
            return finish(["error": "error", "message": L("Redirected to \(blocked.host ?? L("other sites")), which the script isn't allowed to connect to (@connect)")])
        }
        if transfer.tooLarge {
            return finish(["error": "error", "message": L("The response is larger than \(UserscriptRules.maxResponseBytes >> 20) MB")])
        }
        if let error = failure as? URLError {
            switch error.code {
            case .cancelled: return finish(["error": "abort", "message": "aborted"])
            case .timedOut: return finish(["error": "timeout", "message": "timeout"])
            default: return finish(["error": "error", "message": error.localizedDescription])
            }
        } else if let failure {
            return finish(["error": "error", "message": failure.localizedDescription])
        }
        guard let http = response as? HTTPURLResponse else { return finish(["error": "error", "message": L("Not an HTTP response")]) }
        if redirects.mode == "error", (300..<400).contains(http.statusCode) {
            return finish(["error": "error", "message": L("The server asked for a redirect (redirect: error)")])
        }
        if !anonymous {
            let set = redirects.setCookies + HTTPCookie.cookies(withResponseHeaderFields: stringHeaders(http), for: http.url ?? url)
            for cookie in set { await profile.setCookie(cookie) }
        }
        return finish(["status": http.statusCode, "statusText": UserscriptRules.statusText(http.statusCode),
                       "finalUrl": (http.url ?? url).absoluteString, "headers": UserscriptRequest.headerText(http),
                       "body": stream ? "" : data.base64EncodedString()])
    }

    static func stringHeaders(_ response: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String { out[key] = "\(value)" }
        }
        return out
    }

    static func encode(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// One request on its own task: collects the body (or hands it on in pieces), says when the head
    /// came and how far it is, and leaves redirects to `RedirectGuard`. Calls come on the session's
    /// serial delegate queue.
    final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let redirects: RedirectGuard
        let keepBody: Bool
        let limit: Int
        var onHead: ((HTTPURLResponse, URL) -> Void)?
        var onProgress: ((Int64, Int64, Data?) -> Void)?
        var streaming = false
        /// Through the proxy: its own certificates (it reads HTTPS) are the ones to accept.
        var proxy: (any LocalProxy)?
        private let lock = NSLock()
        private var body = Data()
        private var pending = Data()
        private var loaded: Int64 = 0
        private var total: Int64 = -1
        private var lastProgress = Date.distantPast
        private var response: URLResponse?
        private var _tooLarge = false
        private var _sentHead = false
        private var continuation: CheckedContinuation<(Data, URLResponse?, Error?), Never>?

        init(redirects: RedirectGuard, keepBody: Bool, limit: Int) {
            self.redirects = redirects
            self.keepBody = keepBody
            self.limit = limit
        }

        var tooLarge: Bool { lock.withLock { _tooLarge } }
        var sentHead: Bool { lock.withLock { _sentHead } }

        func run(_ task: URLSessionDataTask) async -> (Data, URLResponse?, Error?) {
            await withCheckedContinuation { continuation in
                lock.withLock { self.continuation = continuation }
                task.resume()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            await redirects.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let proxy,
               let trust = challenge.protectionSpace.serverTrust, let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
               proxy.isOwn(SecCertificateCopyData(leaf) as Data) {
                return (.useCredential, URLCredential(trust: trust))
            }
            return (.performDefaultHandling, nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
            lock.withLock {
                self.response = response
                total = response.expectedContentLength
                _sentHead = onHead != nil
            }
            if let http = response as? HTTPURLResponse { onHead?(http, http.url ?? dataTask.originalRequest?.url ?? URL(string: "about:blank")!) }
            return .allow
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let report: (Int64, Int64, Data?)? = lock.withLock {
                loaded += Int64(data.count)
                if keepBody {
                    if body.count + data.count > limit { _tooLarge = true; return nil }
                    body.append(data)
                }
                if streaming { pending.append(data) }
                let now = Date()
                guard now.timeIntervalSince(lastProgress) >= 0.25 || pending.count >= 256 << 10 else { return nil }
                lastProgress = now
                defer { pending = Data() }
                return (loaded, total, streaming ? pending : nil)
            }
            if tooLarge { dataTask.cancel(); return }
            if let report { onProgress?(report.0, report.1, report.2) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let (rest, continuation, body, response): (Data?, CheckedContinuation<(Data, URLResponse?, Error?), Never>?, Data, URLResponse?) = lock.withLock {
                let rest: Data? = streaming || loaded > 0 ? pending : nil
                pending = Data()
                defer { self.continuation = nil }
                return (rest, self.continuation, self.body, self.response)
            }
            if let rest, error == nil, onProgress != nil {
                let (loaded, total) = lock.withLock { (self.loaded, self.total) }
                onProgress?(loaded, total, streaming ? rest : nil)
            }
            continuation?.resume(returning: (body, response, error))
        }
    }

    /// Follows redirects only to hosts the script may reach, and sends each host only its own cookies.
    final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let mode: String
        let policy: NetworkPolicy
        let network: [HostPattern]
        let pageHost: String?
        let anonymous: Bool
        let scriptCookie: Bool
        let origin: URL
        private let lock = NSLock()
        private var cookies: [HTTPCookie]
        private var _blocked: URL?
        private var _setCookies: [HTTPCookie] = []

        init(mode: String, policy: NetworkPolicy, network: [HostPattern], pageHost: String?, cookies: [HTTPCookie], anonymous: Bool,
             scriptCookie: Bool, origin: URL) {
            self.mode = mode
            self.policy = policy
            self.network = network
            self.pageHost = pageHost
            self.cookies = cookies
            self.anonymous = anonymous
            self.scriptCookie = scriptCookie
            self.origin = origin
        }

        var blocked: URL? { lock.withLock { _blocked } }
        var setCookies: [HTTPCookie] { lock.withLock { _setCookies } }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard mode == "follow" else { return nil }
            var refused = false
            if let next = request.url, case .refuse = Firewall.shared.screen(next, within: policy) { refused = true }
            guard !refused, let next = request.url, UserscriptRules.allowsConnection(to: next, network: network, pageHost: pageHost) else {
                lock.withLock { _blocked = request.url }
                return nil
            }
            var redirected = request
            let sameHost = next.host?.lowercased() == origin.host?.lowercased()
            if !sameHost { redirected.setValue(nil, forHTTPHeaderField: "Authorization") }
            if anonymous {
                redirected.setValue(nil, forHTTPHeaderField: "Cookie")
            } else if scriptCookie {
                // The script's own Cookie header goes to its own host only.
                if !sameHost { redirected.setValue(nil, forHTTPHeaderField: "Cookie") }
            } else {
                let header: String? = lock.withLock {
                    let set = HTTPCookie.cookies(withResponseHeaderFields: UserscriptFetch.stringHeaders(response),
                                                 for: response.url ?? next)
                    _setCookies += set
                    cookies += set
                    return BrowserRequest.cookieHeader(for: next, from: cookies)
                }
                redirected.setValue(header, forHTTPHeaderField: "Cookie")
            }
            return redirected
        }
    }
}
