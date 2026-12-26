import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `GM_xmlhttpRequest` over an HTTP transport, for the platforms where the core has no other client: with the host browser's
/// cookies (unless `anonymous`), and redirects only to hosts the script may reach. With `events` the head and the progress go
/// to the script while it comes; with `stream` the body too, in pieces, and the end is an event after the last one.
/// (Apple's is `UserscriptFetch`, on a URL session.)
public struct ScriptFetcher: Sendable {
    public typealias Events = @MainActor ([String: Any]) -> Void

    public var request: UserscriptRequest
    public var url: URL
    public var policy: NetworkPolicy
    /// The hosts the script may reach (`@connect`).
    public var network: [HostPattern]
    public var pageHost: String?
    /// Those of the browser it runs in.
    public var cookies: [HTTPCookie]
    /// The way to the site.
    public var connection: ConnectionOptions?
    /// ... and the hash of the only public key to accept on it (`HTTPRequest.onlyKey`).
    public var onlyKey: Data?
    public var events: Events?

    public init(_ request: UserscriptRequest, url: URL, policy: NetworkPolicy, network: [HostPattern], pageHost: String?, cookies: [HTTPCookie],
                connection: ConnectionOptions? = nil, onlyKey: Data? = nil, events: Events? = nil) {
        (self.request, self.url, self.policy, self.network, self.pageHost, self.cookies) = (request, url, policy, network, pageHost, cookies)
        (self.connection, self.onlyKey, self.events) = (connection, onlyKey, events)
    }

    /// - Returns: JSON for the script, and the cookies that were set on the way.
    public func run(_ transport: any HTTPTransport) async -> (json: String, cookies: [HTTPCookie]) {
        var course = Course(cookies: cookies)
        let result: [String: Any]
        do { result = try await follow(transport, &course) } catch {
            result = switch error {
            case is CancellationError: ["error": "abort", "message": "aborted"]
            case let error as HTTPTransportError where error.kind == .timedOut: ["error": "timeout", "message": "timeout"]
            case let error as HTTPTransportError: ["error": "error", "message": Job.message(for: error)]
            default: ["error": "error", "message": error.localizedDescription]
            }
        }
        if request.stream == true, course.hasHead {
            await tell("end", result)
            return (Self.encode(["stream": true]), course.set)
        }
        return (Self.encode(result), course.set)
    }

    private struct Course {
        /// What is there now, and what was set.
        var cookies: [HTTPCookie], set: [HTTPCookie] = []
        /// The script was told of the response.
        var hasHead = false
    }

    private static func encode(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private struct Event: @unchecked Sendable { let values: [String: Any] }
    private func tell(_ phase: String, _ values: [String: Any]) async {
        guard let events else { return }
        let event = Event(values: values.merging(["type": "xhr", "id": request.id, "phase": phase]) { $1 })
        await events(event.values)
    }

    private func follow(_ transport: any HTTPTransport, _ course: inout Course) async throws -> [String: Any] {
        let isAnonymous = request.anonymous == true, mode = request.redirect ?? "follow"
        guard let first = request.urlRequest(cookieHeader: isAnonymous ? nil : BrowserRequest.cookieHeader(for: url, from: course.cookies)) else {
            return ["error": "error", "message": L("GM_xmlhttpRequest: bad URL")]
        }
        /// The script's own `Cookie` goes to its own host only.
        let hasOwnCookie = request.headers?.keys.contains { $0.lowercased() == "cookie" } == true
        var ask = HTTPRequest(url: url, method: first.httpMethod ?? "GET", headers: (first.allHTTPHeaderFields ?? [:]).sorted { $0.key < $1.key }.map { HTTPHeader($0.key, $0.value) },
                              body: first.httpBody, timeout: first.timeoutInterval, policy: policy, connection: connection)
        ask.onlyKey = onlyKey
        for hop in 0... {
            if case .refuse(let error) = Firewall.shared.screen(ask.url, within: policy, proxied: connection != nil) {
                return ["error": "error", "message": error.localizedDescription]
            }
            let response = try await transport.send(ask)
            guard let head = HTTPURLResponse(url: response.url, statusCode: response.status, httpVersion: "HTTP/1.1",
                                             headerFields: Dictionary(response.headers.map { ($0.name, $0.value) }) { $0 + ", " + $1 }) else { throw HTTPTransportError(.invalidResponse, "") }
            if !isAnonymous {
                let new = response.headers.filter { $0.name == "set-cookie" }.flatMap { HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": $0.value], for: response.url) }
                course.set += new
                course.cookies.removeAll { old in new.contains { ($0.name, $0.domain, $0.path) == (old.name, old.domain, old.path) } }
                course.cookies += new
            }
            guard let next = HTTPRedirects.target(of: response), mode != "manual" else { return try await take(response, head, &course) }
            response.body.cancel()
            if mode == "error" { return ["error": "error", "message": L("The server asked for a redirect (redirect: error)")] }
            guard UserscriptRules.allowsConnection(to: next, network: network, pageHost: pageHost) else {
                return ["error": "error", "message": L("Redirected to \(next.host ?? L("other sites")), which the script isn't allowed to connect to (@connect)")]
            }
            guard hop < HTTPRedirects.defaultLimit else { throw HTTPTransportError(.tooManyRedirects, "") }
            ask = HTTPRedirects.nextRequest(after: ask, status: response.status, to: next)
            if next.host?.lowercased() != url.host?.lowercased() { ask.setHeader("Authorization", nil) }
            if isAnonymous || hasOwnCookie {
                if isAnonymous || next.host?.lowercased() != url.host?.lowercased() { ask.setHeader("Cookie", nil) }
            } else { ask.setHeader("Cookie", BrowserRequest.cookieHeader(for: next, from: course.cookies)) }
        }
        return [:]
    }

    private func take(_ response: HTTPResponse, _ head: HTTPURLResponse, _ course: inout Course) async throws -> [String: Any] {
        let streams = request.stream == true, status = response.status
        let facts: [String: Any] = ["status": status, "statusText": UserscriptRules.statusText(status), "finalUrl": response.url.absoluteString, "headers": UserscriptRequest.headerText(head)]
        if events != nil {
            course.hasHead = true
            await tell("head", facts)
        }
        var body = Data(), piece = Data(), loaded = 0, told = Date()
        func progress() async {
            var values: [String: Any] = ["loaded": loaded, "total": Job.isCompressed(response) ? -1 : response.expectedLength ?? -1]
            if streams { values["chunk"] = piece.base64EncodedString() }
            piece = Data()
            told = Date()
            await tell("progress", values)
        }
        for try await data in response.body {
            loaded += data.count
            if streams { piece.append(data) } else {
                guard body.count + data.count <= UserscriptRules.maxResponseBytes else {
                    response.body.cancel()
                    return ["error": "error", "message": L("The response is larger than \(UserscriptRules.maxResponseBytes >> 20) MB")]
                }
                body.append(data)
            }
            if events != nil, told.timeIntervalSinceNow < -0.25 || piece.count >= 256 << 10 { await progress() }
        }
        try Task.checkCancellation()
        if events != nil, loaded > 0 { await progress() }
        return facts.merging(["body": streams ? "" : body.base64EncodedString()]) { $1 }
    }
}
