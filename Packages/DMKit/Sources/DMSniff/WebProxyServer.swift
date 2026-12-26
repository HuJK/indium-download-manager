// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The proxy that lets an Android application answer its web views' requests
/// (`WebViewClient.shouldInterceptRequest`). An application's data store
/// connects through it with HTTP CONNECT on loopback, authenticated by the
/// run's credential; the proxy ends TLS with a certificate of its own for the
/// host, which only the device's web views accept, and asks
/// the handler about each HTTP/1.1 request. A request the application does
/// not answer goes to its server over a connection of the proxy's own
/// (Indium: also for HTTPS, which went through a URL session before; the
/// decision on a response's head works the same either way). A WebSocket
/// becomes a tunnel to its server.
///
/// Indium: how it connects and ends TLS is the platform's (`WebProxyNetwork`); the rest is the same everywhere.
public final class WebProxyServer: LocalProxy, @unchecked Sendable {
    public let network: any WebProxyNetwork
    public let credential: WebProxyCredential
    /// Hosts the proxy reaches at another address (tests).
    public var addresses: [String: String] = [:]

    private weak var handler: (any WebProxyHandler)?
    /// Called once, on the proxy's queue, when a listener fails, as iOS's
    /// reclaiming of a suspended application's sockets makes it do; the
    /// proxy has stopped by then.
    public var failed: (@Sendable () -> Void)?
    /// Indium: for an engine that shows a page of its own where none came (Chromium). A page load that comes to nothing is
    /// answered with 204 then, which leaves the page there was, and this says why: an error, or nil: the app took the response
    /// over (told of every request it took, also those that load no page). Set before `start`.
    public var cameToNothing: (@Sendable (WebProxyRequest, URLError.Code?) -> Void)?
    private let queue = DispatchQueue(label: "andarium.web-proxy")
    // The rest is touched on `queue` only.
    private var listener: (any WebProxyListener)?
    private var connections: [ObjectIdentifier: any WebProxyConnection] = [:]
    private var hsts = WebProxyHSTS()
    private var certificates: [WebProxyAuthority: Data] = [:]
    /// Indium: servers the application went on with although the device does not trust their
    /// certificate. What they say about security is not kept (RFC 6797, 8.1): it would lock the user out.
    private var overridden: Set<WebProxyAuthority> = []
    /// Indium: when connections made until then stopped being good for a server (`dropConnections`).
    private var dropped: [WebProxyAuthority: Date] = [:]
    private var served: [String] = []
    /// Why the network failed the last load of a document, by its URL (at most 64).
    private var failures: [(url: String, code: URLError.Code)] = []
    /// Responses taken over in the last seconds: a client retries a request whose body broke off
    /// (URLSession does it twice for a GET), and the retry must not reach the server again.
    private var takes: [(uid: Int, method: String, url: String, status: Int, fields: [WebProxyHead.Field], at: Date)] = []
    private var stopped = false
    /// Indium: the clients whose HttpOnly cookies the proxy keeps (`WebProxyCookieVault`); a
    /// first-party client is the application's own requests for that client.
    private var vaults: [Int: (vault: WebProxyCookieVault, firstParty: Bool)] = [:]

    /// Indium: where the proxy may connect; nil for anywhere.
    let gate: (any WebProxyGate)?

    public init(network: any WebProxyNetwork, credential: WebProxyCredential, handler: any WebProxyHandler, gate: (any WebProxyGate)? = nil) {
        self.network = network
        self.credential = credential
        self.handler = handler
        self.gate = gate
    }

    /// The loopback port the data stores connect to; 0 until started.
    public var port: UInt16 { queue.sync { listener?.port ?? 0 } }

    /// Starts listening on loopback, on a port the system picks.
    public func start() async throws {
        let listener = try await network.listen(queue, accept: { [weak self] in self?.accept($0) }, failed: { [weak self] in
            guard let self, !self.stopped else { return }
            self.halt()
            self.failed?()
        })
        queue.sync { self.listener = listener }
    }

    /// Whether it still takes connections (Indium). iOS may take a suspended or locked
    /// application's sockets back without a word to the listener: `failed` is not called then, and
    /// every page behind the proxy would fail.
    public func isListening() async -> Bool { await queue.sync { stopped ? nil : listener }?.isListening() ?? false }

    /// Stops listening and ends every connection.
    public func stop() {
        queue.sync { halt() }
    }

    private func halt() {
        dispatchPrecondition(condition: .onQueue(queue))
        stopped = true
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.close() }
        connections.removeAll()
    }

    /// Indium: keeps the HttpOnly cookies of client `uid` in `vault` (nil: hands them on again).
    /// `firstParty`: the client is the application's own requests, which go like a page the user opened.
    public func keepCookies(_ vault: WebProxyCookieVault?, for uid: Int, firstParty: Bool) {
        queue.sync { vaults[uid] = vault.map { ($0, firstParty) } }
    }

    public func isOwn(_ leaf: Data) -> Bool { network.isOwn(leaf) }

    /// Indium: where client `uid` finds the proxy, and who it says it is.
    public func address(uid: Int) -> (port: UInt16, user: String, password: String) { (port, credential.user(uid: uid), credential.secret) }

    /// The certificate (DER) of the server that last answered a document
    /// at `url` over the network: empty when the application served it, nil
    /// when the proxy has not loaded it.
    public func certificate(for url: String) -> Data? {
        queue.sync {
            if served.contains(url) { return Data() }
            guard let components = URLComponents(string: url), components.scheme?.lowercased() == "https",
                  let host = components.host?.lowercased() else { return nil }
            return certificates[WebProxyAuthority(host: host, port: components.port ?? 443)]
        }
    }

    /// Why the network failed the last load of the document at `url`,
    /// which WebKit sees only as a closed connection: nil when it answered,
    /// the application did, or the proxy has not loaded it.
    public func failure(for url: String) -> URLError.Code? {
        queue.sync { failures.last { $0.url == url }?.code }
    }

    /// The URL error code for a failure to reach a server.
    private func failure(of error: any Error) -> URLError.Code { (error as? URLError)?.code ?? network.failure(of: error) }

    /// On `queue`.
    private func note(failure code: URLError.Code?, for url: String) {
        failures.removeAll { $0.url == url }
        guard let code else { return }
        failures.append((url, code))
        if failures.count > 64 { failures.removeFirst() }
    }

    // MARK: Connections

    /// Keeps a connection until it ends. False: the proxy has stopped, and it is closed.
    private func track(_ connection: any WebProxyConnection) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped else {
            connection.close()
            return false
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.whenClosed { [weak self] in self?.queue.async { self?.connections[id] = nil } }
        return true
    }

    private func accept(_ connection: any WebProxyConnection) {
        guard track(connection) else { return }
        let stream = WebProxyStream(connection)
        Task {
            do {
                try await self.greet(stream)
            } catch {
                stream.close()
            }
        }
    }

    /// Reads the client's CONNECT, with its credential, and carries on the tunnel.
    private func greet(_ stream: WebProxyStream) async throws {
        while true {
            guard let head = try await stream.head() else { return stream.close() }
            guard let uid = credential.uid(authorization: head.field("Proxy-Authorization")) else {
                // WebKit asks without the credential first, then on the same connection with it.
                stream.write(WebProxyHead.response(status: 407, fields: [
                    .init("Proxy-Authenticate", "Basic realm=\"Indium\""), .init("Content-Length", "0"),
                ]).serialized)
                continue
            }
            guard head.method == "CONNECT", let authority = WebProxyAuthority(head.target, defaultPort: 443) else {
                stream.write(WebProxyHead.response(status: 405, fields: [
                    .init("Content-Length", "0"), .init("Connection", "close"),
                ]).serialized)
                return stream.close()
            }
            stream.write(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
            guard try await stream.fill() else { return stream.close() }
            if stream.buffer.first == 0x16 {
                // TLS ends here, with the certificate for the host.
                let inner = try await network.serve(stream.connection, beginning: stream.buffer)
                guard tracked(inner) else { return }
                await carry(WebProxyStream(inner), secure: true, authority: authority, uid: uid)
            } else {
                await carry(stream, secure: false, authority: authority, uid: uid)
            }
            return
        }
    }

    // MARK: Requests

    /// Answers the requests on one connection to `authority`, one after another.
    private func carry(_ stream: WebProxyStream, secure: Bool, authority: WebProxyAuthority, uid: Int) async {
        var upstream: WebProxyUpstream?
        // A WebSocket's tunnel keeps the connection.
        var tunnelled = false
        defer {
            upstream?.close()
            if !tunnelled { stream.close() }
        }
        do {
            while true {
                guard var head = try await stream.head() else { return }
                if head.field("Expect")?.lowercased() == "100-continue" {
                    stream.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                }
                var decoder = WebProxyBodyDecoder(.of(request: head))
                var body = Data()
                while !decoder.finished {
                    if stream.buffer.isEmpty { guard try await stream.fill() else { return } }
                    body.append(try decoder.feed(&stream.buffer))
                }
                let url = head.target.hasPrefix("/") ? authority.origin(secure: secure) + head.target : head.target
                var request = WebProxyRequest(uid: uid, url: url, method: head.method,
                                              fields: head.fields.filter { $0.name.caseInsensitiveCompare("Expect") != .orderedSame })
                // Indium: the cookies the proxy keeps for this client go with the request.
                let cookies = keptCookies(&head, &request)
                // Indium: `navigation`, not `document`: plain-HTTP sites get no `Sec-Fetch-Dest`.
                if request.navigation { queue.sync { note(failure: nil, for: url) } }
                if !secure, queue.sync(execute: { hsts.upgrades(host: authority.host) }) {
                    let secureURL = WebProxyAuthority(host: authority.host, port: authority.port == 80 ? 443 : authority.port)
                        .origin(secure: true) + head.target
                    stream.write(WebProxyHead.response(status: 307, fields: [
                        .init("Location", secureURL), .init("Non-Authoritative-Reason", "HSTS"),
                        .init("Content-Length", "0"),
                    ]).serialized)
                    if head.closes { return }
                    continue
                }
                if head.isWebSocket {
                    try await tunnel(stream, head: head, request: request, secure: secure, authority: authority, cookies: cookies)
                    tunnelled = true
                    return
                }
                if let taken = queue.sync(execute: { recentTake(of: request) }) {
                    handOver(stream, request, status: taken.status, fields: taken.fields)
                    tunnelled = true
                    return
                }
                let keep: Bool
                request.body = body.isEmpty ? nil : body
                if let answer = await handler?.answer(request) {
                    if let cameToNothing, answer.fields.contains(where: { $0.name == webProxyTakenField }) {
                        cameToNothing(request, nil)
                        if request.navigation {
                            tunnelled = true
                            return leaveThePage(stream)
                        }
                    }
                    if request.document { queue.sync { remember(served: url) } }
                    keep = try await write(answer, to: stream, method: head.method)
                } else {
                    if request.document { queue.sync { served.removeAll { $0 == url } } }
                    var outcome = Outcome.refused
                    // A kept connection the server closed meanwhile gets one more try on a new one.
                    var tries = 0
                    while case .refused = outcome, tries < 2 {
                        tries += 1
                        if !isUsable(upstream) || tries > 1 {
                            upstream?.close()
                            do {
                                upstream = try await WebProxyUpstream.open(authority, secure: secure, server: self,
                                                                           request: request)
                            } catch let refused as WebProxyRefused {
                                // Indium: said to the page instead of a connection that breaks off.
                                stream.writeThenClose(WebProxyHead.response(status: 403, fields: [
                                    .init("Content-Type", "text/html; charset=utf-8"), .init("Cache-Control", "no-store"),
                                    .init("Content-Length", String(refused.page.count)), .init("Connection", "close"),
                                ]).serialized + (head.method.uppercased() == "HEAD" ? Data() : refused.page))
                                tunnelled = true
                                return
                            } catch {
                                if request.navigation {
                                    let code = self.failure(of: error)
                                    queue.sync { note(failure: code, for: url) }
                                    if let cameToNothing {
                                        cameToNothing(request, code)
                                        tunnelled = true
                                        return leaveThePage(stream)
                                    }
                                }
                                throw error
                            }
                            tries = max(tries, 2)
                        }
                        outcome = try await upstream!.exchange(head, body: body, request: request, to: stream,
                                                                server: self, cookies: cookies)
                        if case .finished(false) = outcome {
                            upstream?.close()
                            upstream = nil
                        }
                    }
                    switch outcome {
                    case .finished: keep = true
                    case .broken: return
                    case .refused:
                        // The server closed before it answered.
                        if request.navigation {
                            queue.sync { note(failure: .networkConnectionLost, for: url) }
                            if let cameToNothing {
                                cameToNothing(request, .networkConnectionLost)
                                tunnelled = true
                                leaveThePage(stream)
                            }
                        }
                        return
                    case .taken:
                        // The client's connection closes once the head is out.
                        tunnelled = true
                        return
                    }
                }
                if !keep || head.closes {
                    // The end of the response is still on its way out.
                    stream.finish()
                    tunnelled = true
                    return
                }
            }
        } catch {
            return
        }
    }

    /// Indium: what a request needs for the kept cookies: the vault, the URL and where it stands.
    struct KeptCookies: @unchecked Sendable {
        let vault: WebProxyCookieVault
        let url: URL
        let site: WebProxyCookieVault.Site

        /// A response's fields with the kept `Set-Cookie`s left out.
        func filter(_ fields: [WebProxyHead.Field]) -> [WebProxyHead.Field] {
            let values = fields.filter { $0.name.caseInsensitiveCompare("Set-Cookie") == .orderedSame }
                .flatMap { WebProxyFields.cookies($0.value) }
            guard !values.isEmpty else { return fields }
            let passed = vault.received(values, url: url, site: site)
            return fields.filter { $0.name.caseInsensitiveCompare("Set-Cookie") != .orderedSame }
                + passed.map { .init("Set-Cookie", $0) }
        }
    }

    /// Adds the client's kept cookies to a request's `Cookie` header (the head that goes on the
    /// proxy's own connection, and the request the handler sees).
    private func keptCookies(_ head: inout WebProxyHead, _ request: inout WebProxyRequest) -> KeptCookies? {
        guard let kept = queue.sync(execute: { vaults[request.uid] }), let url = URL(string: request.url) else { return nil }
        let site = WebProxyCookieVault.site(of: request, firstParty: kept.firstParty)
        let header = kept.vault.cookieHeader(sent: request.field("Cookie"), url: url, method: request.method, site: site)
        let isCookie = { (field: WebProxyHead.Field) in field.name.caseInsensitiveCompare("Cookie") == .orderedSame }
        head.fields.removeAll(where: isCookie)
        request.fields.removeAll(where: isCookie)
        if let header {
            head.fields.append(.init("Cookie", header))
            request.fields.append(.init("Cookie", header))
        }
        return KeptCookies(vault: kept.vault, url: url, site: site)
    }

    private func remember(served url: String) {
        served.removeAll { $0 == url }
        served.append(url)
        if served.count > 64 { served.removeFirst() }
    }

    /// Writes the application's response; false when the connection cannot go on.
    private func write(_ answer: WebProxyAnswer, to stream: WebProxyStream, method: String) async throws -> Bool {
        var fields = answer.fields.filter {
            WebProxyFields.writable($0)
                && !["content-length", "transfer-encoding", "connection", "keep-alive"].contains($0.name.lowercased())
        }
        let status = (200...599).contains(answer.status) ? answer.status : 200
        let bodiless = method.caseInsensitiveCompare("HEAD") == .orderedSame || status == 204 || status == 304
        let said = answer.fields.first { $0.name.lowercased() == "content-length" }?.value
        fields += bodiless ? WebProxyHead.lengthOfNothing(method: method, status: status, said: said) : [.init("Transfer-Encoding", "chunked")]
        stream.write(WebProxyHead.response(status: status, fields: fields).serialized)
        do {
            for try await bytes in answer.body where !bodiless {
                try await stream.send(WebProxyChunk.encode(bytes))
            }
        } catch {
            return false
        }
        if !bodiless { stream.write(WebProxyChunk.last) }
        return true
    }

    /// A WebSocket's handshake goes to its server, and the connection becomes a tunnel to it.
    /// Indium: the answer's HttpOnly cookies stay with the proxy, as any response's do.
    private func tunnel(_ stream: WebProxyStream, head: WebProxyHead, request: WebProxyRequest, secure: Bool,
                        authority: WebProxyAuthority, cookies: KeptCookies?) async throws {
        let upstream = try await WebProxyUpstream.open(authority, secure: secure, server: self, request: request)
        var handshake = head
        handshake.fields = head.fields.filter {
            !["proxy-authorization", "proxy-connection"].contains($0.name.lowercased())
        }
        upstream.stream.write(handshake.serialized)
        if !stream.buffer.isEmpty {
            upstream.stream.write(stream.buffer)
            stream.buffer.removeAll()
        }
        guard var answer = try await upstream.stream.head() else {
            upstream.close()
            return stream.close()
        }
        if let cookies { answer.fields = cookies.filter(answer.fields) }
        stream.write(answer.serialized)
        if !upstream.stream.buffer.isEmpty {
            stream.write(upstream.stream.buffer)
            upstream.stream.buffer.removeAll()
        }
        WebProxyStream.pump(stream, upstream.stream)
        WebProxyStream.pump(upstream.stream, stream)
    }

    enum Outcome {
        /// The response went to the client; the upstream connection stays when true.
        case finished(Bool)
        /// The response broke off after it began.
        case broken
        /// No response began: the request may go another way.
        case refused
        /// The app took the response over; the client got its head and the connection is closing.
        case taken
    }

    // MARK: Shared with the proxy's own connections (on `queue`)

    func noteCertificate(_ certificate: Data, for authority: WebProxyAuthority) {
        queue.async { self.certificates[authority] = certificate }
    }

    func noteSecurity(_ head: WebProxyHead, from authority: WebProxyAuthority) {
        guard let value = head.field("Strict-Transport-Security") else { return }
        queue.async {
            guard !self.overridden.contains(authority) else { return }
            self.hsts.note(host: authority.host, value: value)
        }
    }

    /// Whether a host asked to be reached over good HTTPS only (Indium): no going on with a bad certificate.
    public func requiresSecure(host: String) -> Bool { queue.sync { hsts.upgrades(host: host) } }

    /// Connections to a server made so far are not used for another request (Indium).
    public func dropConnections(host: String, port: Int) {
        queue.sync { dropped[WebProxyAuthority(host: host.lowercased(), port: port)] = Date() }
    }

    private func isUsable(_ upstream: WebProxyUpstream?) -> Bool {
        guard let upstream, !upstream.closed else { return false }
        return queue.sync { dropped[upstream.authority].map { $0 < upstream.opened } ?? true }
    }

    func noteOverride(_ on: Bool, for authority: WebProxyAuthority) {
        queue.async { if on { self.overridden.insert(authority) } else { self.overridden.remove(authority) } }
    }

    func address(of host: String) -> String {
        queue.sync { addresses[host] ?? host }
    }

    var handlerQueue: DispatchQueue { queue }

    func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
        await handler?.responded(request, status: status, fields: fields) ?? .pass
    }

    func wantsBeginning(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) -> Bool {
        handler?.wantsBeginning(request, status: status, fields: fields) ?? false
    }

    func began(_ request: WebProxyRequest, fields: [WebProxyHead.Field], with bytes: Data) {
        handler?.began(request, fields: fields, with: bytes)
    }

    func trust(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool {
        await handler?.proceed(request, certificate: certificate, error: error) ?? false
    }

    func tracked(_ connection: any WebProxyConnection) -> Bool {
        queue.sync { track(connection) }
    }
}

extension WebProxyServer {
    /// On `queue`.
    func noteTake(of request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) {
        let now = Date()
        takes.removeAll { now.timeIntervalSince($0.at) > 3 }
        takes.append((request.uid, request.method, request.url, status, fields, now))
    }

    /// On `queue`.
    private func recentTake(of request: WebProxyRequest) -> (status: Int, fields: [WebProxyHead.Field])? {
        let now = Date()
        takes.removeAll { now.timeIntervalSince($0.at) > 3 }
        return takes.last { $0.uid == request.uid && $0.method == request.method && $0.url == request.url }
            .map { ($0.status, $0.fields) }
    }

    /// The page that asked for another stays as it is.
    private func leaveThePage(_ stream: WebProxyStream) {
        stream.writeThenClose(WebProxyHead.response(status: 204, fields: [.init("Connection", "close")]).serialized)
    }

    /// The client gets a taken response's head, then the connection ends without the body.
    func handOver(_ stream: WebProxyStream, _ request: WebProxyRequest, status: Int, fields received: [WebProxyHead.Field]) {
        if let cameToNothing {
            cameToNothing(request, nil)
            if request.navigation { return leaveThePage(stream) }
        }
        var fields = received.filter {
            !["content-encoding", "content-length", "transfer-encoding", "connection", "keep-alive", "set-cookie"]
                .contains($0.name.lowercased())
        }
        fields.append(.init(webProxyTakenField, "1"))
        fields.append(.init("Transfer-Encoding", "chunked"))
        stream.writeThenClose(WebProxyHead.response(status: status, fields: fields).serialized)
    }
}

/// A connection of the proxy's own to a server, for HTTP/1.1 requests one
/// after another or a WebSocket's tunnel. TLS is the device's, with the
/// application's word on a certificate the device does not trust.
final class WebProxyUpstream: @unchecked Sendable {
    let stream: WebProxyStream
    let authority: WebProxyAuthority
    let secure: Bool
    let opened = Date()
    var closed: Bool { stream.ended }

    private init(_ stream: WebProxyStream, authority: WebProxyAuthority, secure: Bool) {
        self.stream = stream
        self.authority = authority
        self.secure = secure
    }

    static func open(_ authority: WebProxyAuthority, secure: Bool, server: WebProxyServer,
                     request: WebProxyRequest) async throws -> WebProxyUpstream {
        let judge: WebProxyJudge = { [weak server] leaf, distrust in
            guard let server else { return false }
            if let leaf { server.noteCertificate(leaf, for: authority) }
            guard let leaf, let distrust else {
                if distrust == nil { server.noteOverride(false, for: authority) }
                return distrust == nil
            }
            let goOn = await server.trust(request, certificate: leaf, error: distrust)
            if goOn { server.noteOverride(true, for: authority) }
            return goOn
        }
        let connection = try await WebProxyDial.open(server.address(of: authority.host), port: UInt16(authority.port), name: authority.host, uid: request.uid,
                                                     gate: server.gate, network: server.network, judge: secure ? judge : nil)
        guard server.tracked(connection) else { throw CancellationError() }
        return WebProxyUpstream(WebProxyStream(connection), authority: authority, secure: secure)
    }

    func close() { stream.close() }

    /// Sends one request and writes its response to `client`, framed anew.
    func exchange(_ head: WebProxyHead, body: Data, request: WebProxyRequest, to client: WebProxyStream,
                  server: WebProxyServer, cookies: WebProxyServer.KeptCookies? = nil) async throws -> WebProxyServer.Outcome {
        var fields = WebProxyFields.upstream(head.fields, dropping: ["content-length", "expect", "accept-encoding"])
        // Indium: only codings the proxy undoes, so a body the app takes over can be decoded.
        if let asked = head.field("Accept-Encoding"), let acceptable = WebProxyContentCoding.acceptable(asked) {
            fields.append(.init("Accept-Encoding", acceptable))
        }
        if !body.isEmpty || ["POST", "PUT", "PATCH"].contains(head.method.uppercased()) {
            fields.append(.init("Content-Length", String(body.count)))
        }
        var out = WebProxyHead.request(method: head.method, target: head.target, fields: fields).serialized
        out.append(body)
        stream.write(out)
        var began = false
        do {
            var response: WebProxyHead
            repeat {
                guard let next = try await stream.head() else { return .refused }
                response = next
            } while response.status >= 100 && response.status < 200
            if let cookies { response.fields = cookies.filter(response.fields) }
            if secure { server.noteSecurity(response, from: authority) }
            let framing = WebProxyBody.of(response: response, method: head.method)
            if case let .take(sink) = await server.responded(request, status: response.status, fields: response.fields) {
                began = true
                server.handlerQueue.sync { server.noteTake(of: request, status: response.status, fields: response.fields) }
                server.handOver(client, request, status: response.status, fields: response.fields)
                // A body that ends with the connection must not look whole when the app closed it.
                let stopped = StopFlag()
                sink.begin(cancel: { [stream] in
                    stopped.set()
                    stream.close()
                })
                var decoder = WebProxyBodyDecoder(framing)
                // The sink gets the content itself, not its coding.
                let codings = WebProxyContentCoding.codings(response.fields)
                let content = codings.count == 1 ? server.network.decoder(codings[0]) : nil
                do {
                    if !codings.isEmpty, content == nil { throw URLError(.cannotDecodeContentData) }
                    while !decoder.finished {
                        if stream.buffer.isEmpty {
                            guard try await stream.fill(), !stopped.isSet else {
                                if framing == .close, !stopped.isSet { break }
                                throw URLError(stopped.isSet ? .cancelled : .networkConnectionLost)
                            }
                        }
                        var bytes = try decoder.feed(&stream.buffer)
                        if let content { bytes = try content.feed(bytes) }
                        if !bytes.isEmpty { sink.receive(bytes) }
                    }
                    if !stopped.isSet, let content {
                        let rest = try content.finish()
                        if !rest.isEmpty { sink.receive(rest) }
                    }
                    sink.finish(stopped.isSet ? URLError(.cancelled) : nil)
                } catch is WebProxyCorrupt {
                    stream.close()
                    sink.finish(URLError(.cannotDecodeContentData))
                } catch {
                    sink.finish(error)
                }
                return .taken
            }
            var fields = response.fields.filter {
                !["content-length", "transfer-encoding", "connection", "keep-alive"].contains($0.name.lowercased())
            }
            fields += framing == .none ? WebProxyHead.lengthOfNothing(method: head.method, status: response.status, said: response.field("Content-Length"))
                : [.init("Transfer-Encoding", "chunked")]
            client.write(WebProxyHead.response(status: response.status, fields: fields).serialized)
            began = true
            var decoder = WebProxyBodyDecoder(framing)
            var beginning = framing != .none && server.wantsBeginning(request, status: response.status, fields: response.fields)
                ? WebProxyBeginning(fields: response.fields, server.network) : nil
            while !decoder.finished {
                if stream.buffer.isEmpty {
                    guard try await stream.fill() else {
                        if framing == .close { break }
                        return .broken
                    }
                }
                let bytes = try decoder.feed(&stream.buffer)
                if let found = beginning?.add(bytes) {
                    beginning = nil
                    server.began(request, fields: response.fields, with: found)
                }
                // The page may leave in the middle: then the rest is not read from the server either.
                try await client.send(WebProxyChunk.encode(bytes))
            }
            if let short = beginning?.bytes, !short.isEmpty { server.began(request, fields: response.fields, with: short) }
            if framing != .none { client.write(WebProxyChunk.last) }
            return .finished(framing != .close && !response.closes)
        } catch {
            return began ? .broken : .refused
        }
    }
}

/// The first bytes of a body on its way to the page (Indium).
struct WebProxyBeginning {
    static let size = 512
    private(set) var bytes = Data()
    private let content: (any WebProxyDecoder)?
    private var broken = false

    init(fields: [WebProxyHead.Field], _ network: any WebProxyNetwork) {
        let codings = WebProxyContentCoding.codings(fields)
        content = codings.count == 1 ? network.decoder(codings[0]) : nil
        broken = !codings.isEmpty && content == nil
    }

    /// Adds what arrived; returns the beginning once there is enough of it (or no more to expect).
    mutating func add(_ more: Data) -> Data? {
        guard !broken else { return Data() }
        if let content {
            // A little of the compressed body is plenty for the beginning.
            guard let plain = try? content.feed(Data(more.prefix(4096))) else { broken = true; return bytes }
            bytes.append(plain)
            if more.count > 4096 { return Data(bytes.prefix(Self.size)) }
        } else {
            bytes.append(more.prefix(Self.size))
        }
        return bytes.count >= Self.size ? Data(bytes.prefix(Self.size)) : nil
    }
}

/// A connection read as a byte stream with a buffer. One task reads it
/// at a time; writes queue in order.
public final class WebProxyStream: @unchecked Sendable {
    public let connection: any WebProxyConnection
    public var buffer = Data()
    public private(set) var ended = false

    public init(_ connection: any WebProxyConnection) {
        self.connection = connection
    }

    /// Reads what arrives next into the buffer; false at the end.
    public func fill() async throws -> Bool {
        if ended { return false }
        do {
            let data = try await connection.receive()
            if data.isEmpty { ended = true }
            buffer.append(data)
            return !data.isEmpty
        } catch {
            ended = true
            throw error
        }
    }

    /// The next message head; nil when the connection ends first.
    public func head() async throws -> WebProxyHead? {
        while true {
            if let end = WebProxyHead.end(in: buffer) {
                let data = buffer.prefix(end)
                buffer.removeFirst(end)
                guard let head = WebProxyHead(Data(data)) else { throw WebProxyBodyDecoder.Failure.malformed }
                return head
            }
            if buffer.count > WebProxyHead.limit { throw WebProxyBodyDecoder.Failure.malformed }
            guard try await fill() else { return nil }
        }
    }

    public func write(_ data: Data) {
        if !data.isEmpty { connection.write(data) }
    }

    /// Writes and waits until the connection took it (Indium): a reader that is slow slows the sender
    /// down, instead of everything piling up in memory, and one that left is an error.
    public func send(_ data: Data) async throws {
        if !data.isEmpty { try await connection.send(data) }
    }

    public func close() {
        ended = true
        connection.close()
    }

    /// Sends `data`, then closes once the connection took it.
    public func writeThenClose(_ data: Data) {
        ended = true
        connection.write(data)
        connection.finish()
    }

    /// Ends the connection after everything written so far (Indium): a cancel right after a write can
    /// lose the write.
    public func finish() {
        ended = true
        connection.finish()
    }

    /// Copies what `from` reads to `to` until either ends.
    public static func pump(_ from: WebProxyStream, _ to: WebProxyStream) {
        Task {
            var whole = false
            do {
                while true {
                    if !from.buffer.isEmpty {
                        let bytes = from.buffer
                        from.buffer.removeAll()
                        to.write(bytes)
                    }
                    guard try await from.fill() else { break }
                }
                whole = true
            } catch {}
            // A connection that broke off must not look like one that ended.
            if whole { to.finish() } else { to.close() }
            from.close()
        }
    }
}

/// Set once the app stopped a taken response (Indium).
private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
