import DMSniff
import DMWeb
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The proxy that all web views of the app have. Android has one for the whole app, and WebView2 takes one when its processes begin, for
/// good; it is the profiles that are to have different ways: they say who they are, and this sends each on by its own (`WebRoute`), which
/// may change at any time. What goes straight is only passed on, TLS and all: the site sees the web view itself.
public final class Crossing: @unchecked Sendable {
    /// Who a profile is, and how the web view knows who asks.
    public let credential = WebProxyCredential()
    public let realm = UUID().uuidString
    /// The field of an answer that says why there is none (`URLError.Code`): what a page gets while nobody hears `cameToNothing`.
    public static let failure = "x-indium-failure"
    /// Hears of a page load that came to nothing, which is answered with 204 then (`WebProxyServer.cameToNothing`); by the profile's
    /// number. Set before `start`.
    public var cameToNothing: (@Sendable (WebProxyRequest, URLError.Code?) -> Void)?

    private let network: any WebProxyNetwork
    private let lock = NSLock()
    private var listener: (any WebProxyListener)?
    private var routes: [Int: WebRoute] = [:]
    /// Why a tunnel did not come about: the web view does not say.
    private var failures: [(profile: Int, authority: WebProxyAuthority, code: URLError.Code)] = []

    public init(_ network: any WebProxyNetwork) { self.network = network }

    public func start(failed: @escaping @Sendable () -> Void) async throws -> UInt16 {
        let listener = try await network.listen({ [weak self] in self?.accept($0) }, failed: failed)
        lock.withLock { self.listener = listener }
        return listener.port
    }

    public func set(_ route: WebRoute, for profile: Int) { lock.withLock { routes[profile] = route } }

    public func failure(_ profile: Int, host: String, port: Int) -> URLError.Code? {
        let authority = WebProxyAuthority(host: host.lowercased(), port: port)
        return lock.withLock { failures.last { $0.profile == profile && $0.authority == authority }?.code }
    }

    private func note(_ code: URLError.Code?, _ profile: Int, _ authority: WebProxyAuthority) {
        lock.withLock {
            failures.removeAll { $0.profile == profile && $0.authority == authority }
            if let code { failures.append((profile, authority, code)) }
            if failures.count > 64 { failures.removeFirst() }
        }
    }

    private func accept(_ link: any WebProxyLink) {
        let stream = WebProxyStream(link: link)
        Task {
            do {
                try await stream.open()
                try await serve(stream)
            } catch { stream.close() }
        }
    }

    private static func answer(_ status: Int, _ fields: [WebProxyHead.Field] = []) -> Data { WebProxyHead.response(status: status, fields: fields + [.init("Content-Length", "0")]).serialized }

    private func serve(_ client: WebProxyStream) async throws {
        while let head = try await client.head() {
            let isTunnel = head.method == "CONNECT"
            guard let profile = credential.uid(authorization: head.field("Proxy-Authorization")) else {
                // A web view asks without it first. What it sent along goes, too: it comes again. (Edge asks some things for itself: it never
                // says who it is, and gets nothing.)
                var body = WebProxyBodyDecoder(isTunnel ? .none : .of(request: head))
                while !body.finished {
                    if client.buffer.isEmpty { guard try await client.fill() else { return client.close() } }
                    _ = try body.feed(&client.buffer)
                }
                client.write(Self.answer(407, [.init("Proxy-Authenticate", "Basic realm=\"\(realm)\"")]))
                continue
            }
            return try await isTunnel ? tunnel(client, head, profile) : pass(client, head, profile)
        }
        client.close()
    }

    /// The way of a profile to a server; TLS, if any, is not begun yet.
    private func open(_ authority: WebProxyAuthority, _ profile: Int) async throws -> WebProxyStream {
        switch lock.withLock({ routes[profile] ?? .none }) {
        case .none: throw URLError(.cannotConnectToHost)
        case .direct: return try await open(authority.host, UInt16(clamping: authority.port), patience: 30)
        case let .proxy(port, user, password):
            let stream = try await open("127.0.0.1", port, patience: 5)
            let who = Data("\(user):\(password)".utf8).base64EncodedString(), to = (authority.host.contains(":") ? "[\(authority.host)]" : authority.host) + ":\(authority.port)"
            stream.write(WebProxyHead.request(method: "CONNECT", target: to, fields: [.init("Host", to), .init("Proxy-Authorization", "Basic " + who)]).serialized)
            guard let answer = try await stream.head(), answer.status == 200 else {
                stream.close()
                throw URLError(.cannotConnectToHost)
            }
            return stream
        }
    }

    private func open(_ host: String, _ port: UInt16, patience: Int) async throws -> WebProxyStream {
        let stream = WebProxyStream(link: network.link(to: host, port: port, tls: nil, patience: patience))
        try await stream.open()
        return stream
    }

    private func reason(_ error: any Error) -> URLError.Code { (error as? URLError)?.code ?? network.failure(of: error) }

    private func tunnel(_ client: WebProxyStream, _ head: WebProxyHead, _ profile: Int) async throws {
        guard let authority = WebProxyAuthority(head.target, defaultPort: 443) else { return client.writeThenClose(Self.answer(400)) }
        let server: WebProxyStream
        do { server = try await open(authority, profile) } catch {
            note(reason(error), profile, authority)
            return client.writeThenClose(Self.answer(502, [.init("Connection", "close")]))
        }
        note(nil, profile, authority)
        client.write(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        Self.join(client, server)
    }

    /// Plain HTTP comes with the whole address, and no tunnel: each request gets a connection of its own.
    private func pass(_ client: WebProxyStream, _ head: WebProxyHead, _ profile: Int) async throws {
        guard let url = URLComponents(string: head.target), url.scheme?.lowercased() == "http", let host = url.host?.lowercased() else {
            return client.writeThenClose(Self.answer(400, [.init("Connection", "close")]))
        }
        let authority = WebProxyAuthority(host: host, port: url.port ?? 80)
        var head = head
        let whole = head.target
        // As it was written: only what comes before the path goes.
        let rest = whole.dropFirst("http://".count), path = rest.firstIndex(where: { "/?#".contains($0) }).map { String(rest[$0...]) } ?? "/"
        head.second = path.hasPrefix("/") ? path : "/" + path
        head.fields.removeAll { ["proxy-authorization", "proxy-connection", "connection"].contains($0.name.lowercased()) }
        let server: WebProxyStream
        do { server = try await open(authority, profile) } catch {
            guard let cameToNothing else {
                return client.writeThenClose(Self.answer(502, [.init(Self.failure, "\(reason(error).rawValue)"), .init("Connection", "close")]))
            }
            let request = WebProxyRequest(uid: profile, url: whole, method: head.method, fields: head.fields)
            guard request.navigation else { return client.close() }
            cameToNothing(request, reason(error))
            return client.writeThenClose(WebProxyHead.response(status: 204, fields: [.init("Connection", "close")]).serialized)
        }
        head.fields.append(.init("Connection", "close"))
        server.write(head.serialized)
        Self.join(client, server)
    }

    private static func join(_ a: WebProxyStream, _ b: WebProxyStream) {
        carry(a, b)
        carry(b, a)
    }

    /// One way; whoever is slow slows the other.
    private static func carry(_ from: WebProxyStream, _ to: WebProxyStream) {
        Task {
            do {
                while true {
                    if !from.buffer.isEmpty {
                        let bytes = from.buffer
                        from.buffer.removeAll()
                        try await to.send(bytes)
                    }
                    guard try await from.fill() else { break }
                }
                to.finish()
            } catch {
                from.close()
                to.close()
            }
        }
    }
}
