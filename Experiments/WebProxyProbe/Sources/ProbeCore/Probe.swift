import Foundation
import WebKit
import WebProxyKit

/// One request the proxy carried.
public struct SeenRequest: Codable, Sendable {
    public var url: String
    public var method: String
    /// Seconds since the case began.
    public var at: Double
    /// WebKit's `Sec-Fetch-Dest`, when the request has one.
    public var destination: String?
    public var userAgent: String?
    public var range: String?
}

/// A server-trust question the web view's delegate was asked.
public struct TrustQuestion: Codable, Sendable {
    public var host: String
    public var at: Double
    /// True when the certificate was the proxy's own leaf.
    public var proxyLeaf: Bool
}

public struct CaseResult: Codable, Sendable {
    public var name: String
    public var url: String
    public var proxied: Bool
    /// What the page reported about itself (JSON).
    public var page: String
    public var requests: [SeenRequest]
    public var trust: [TrustQuestion]
    /// The connections the web view's processes made to the proxy.
    public var tunnels: [TunnelRecord]
}

public struct ProbeItem: Sendable {
    public enum Kind: Sendable { case video, fetch }
    public var name: String
    public var kind: Kind
    public var url: String

    public init(name: String, kind: Kind, url: String) {
        self.name = name
        self.kind = kind
        self.url = url
    }

    public static let standard: [ProbeItem] = [
        ProbeItem(name: "fetch (control)", kind: .fetch,
                  url: "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/bipbop_4x3_variant.m3u8"),
        ProbeItem(name: "HLS, MPEG-TS segments", kind: .video,
                  url: "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/bipbop_4x3_variant.m3u8"),
        ProbeItem(name: "HLS, fMP4 segments", kind: .video,
                  url: "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_fmp4/master.m3u8"),
        ProbeItem(name: "MP4 file", kind: .video,
                  url: "https://interactive-examples.mdn.mozilla.net/media/cc0-videos/flower.mp4"),
        ProbeItem(name: "MP4 file, second host", kind: .video,
                  url: "https://media.w3.org/2010/05/sintel/trailer.mp4"),
    ]

    /// The standard items whose name contains one of the comma-separated words; all of them for nil.
    public static func matching(_ words: String?) -> [ProbeItem] {
        guard let words, !words.isEmpty else { return standard }
        let wanted = words.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return standard.filter { item in wanted.contains { item.name.lowercased().contains($0) } }
    }
}

/// Records what the proxy is asked about and leaves every request to the network.
private final class Recorder: WebProxyHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [SeenRequest] = []
    private let clock: CaseClock

    init(clock: CaseClock) {
        self.clock = clock
    }

    func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? {
        func field(_ name: String) -> String? {
            request.fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        let entry = SeenRequest(url: request.url, method: request.method, at: clock.now,
                                destination: field("Sec-Fetch-Dest"), userAgent: field("User-Agent"),
                                range: field("Range"))
        lock.withLock { seen.append(entry) }
        return nil
    }

    func proceed(_ request: WebProxyRequest, certificate: Data, error: Int) async -> Bool { false }

    func take() -> [SeenRequest] {
        lock.withLock {
            defer { seen.removeAll() }
            return seen
        }
    }
}

/// Loads test pages in a web view, with and without the proxy on its data store, and reports what
/// the proxy saw and whether the media played.
@MainActor
public final class Probe: NSObject, WKNavigationDelegate {
    private let key: WebProxyKey
    private let server: WebProxyServer
    /// The server holds its handler weakly.
    private let recorder: Recorder
    private let relay: Relay
    private let clock: CaseClock
    private var trust: [TrustQuestion] = []

    /// Puts the web view on screen; media may not play in a view that is in no window.
    public var attach: (WKWebView) -> Void = { _ in }
    public var detach: (WKWebView) -> Void = { _ in }
    public var progress: (String) -> Void = { _ in }

    private init(key: WebProxyKey, server: WebProxyServer, recorder: Recorder, relay: Relay, clock: CaseClock) {
        self.key = key
        self.server = server
        self.recorder = recorder
        self.relay = relay
        self.clock = clock
        super.init()
    }

    public static func make() async throws -> Probe {
        let clock = CaseClock()
        let key = try WebProxyKey()
        let recorder = Recorder(clock: clock)
        let server = WebProxyServer(key: key, credential: WebProxyCredential(), handler: recorder)
        try await server.start()
        let relay = try Relay(target: server.port, clock: clock)
        try await relay.start()
        return Probe(key: key, server: server, recorder: recorder, relay: relay, clock: clock)
    }

    public func runAll(_ items: [ProbeItem] = ProbeItem.standard, seconds: Double = 15) async -> [CaseResult] {
        var results: [CaseResult] = []
        for item in items {
            for proxied in [false, true] {
                progress("\(item.name) - \(proxied ? "through the proxy" : "direct")")
                results.append(await run(item, proxied: proxied, seconds: proxied ? seconds : min(seconds, 10)))
            }
        }
        relay.stop()
        server.stop()
        return results
    }

    public func run(_ item: ProbeItem, proxied: Bool, seconds: Double) async -> CaseResult {
        let store = WKWebsiteDataStore.nonPersistent()
        if proxied {
            store.proxyConfigurations = [
                relay.configuration(user: server.credential.user(uid: 0), secret: server.credential.secret),
            ]
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: configuration)
        view.navigationDelegate = self
        attach(view)
        _ = recorder.take()
        _ = relay.take()
        trust = []
        clock.restart()
        view.loadHTMLString(Self.page(item), baseURL: URL(string: "https://probe.example/"))
        try? await Task.sleep(for: .seconds(seconds))
        let state = (try? await view.evaluateJavaScript("JSON.stringify(window.probe || {})")) as? String ?? "{}"
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
        detach(view)
        // Requests still in flight when the page went away.
        try? await Task.sleep(for: .milliseconds(300))
        return CaseResult(name: item.name, url: item.url, proxied: proxied, page: state,
                          requests: recorder.take(), trust: trust, tunnels: relay.take())
    }

    static func page(_ item: ProbeItem) -> String {
        let url = String(data: (try? JSONEncoder().encode(item.url)) ?? Data("\"\"".utf8), encoding: .utf8) ?? "\"\""
        switch item.kind {
        case .fetch:
            return """
            <!doctype html><meta charset="utf-8"><script>
            window.probe = {};
            fetch(\(url), {mode: "no-cors"})
              .then(r => r.arrayBuffer().then(b => { probe.type = r.type; probe.bytes = b.byteLength; probe.done = true; }))
              .catch(e => { probe.error = String(e); });
            </script>
            """
        case .video:
            return """
            <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
            <video id="v" muted autoplay playsinline controls width="300"></video>
            <script>
            window.probe = {events: []};
            const began = performance.now();
            const v = document.getElementById("v");
            let last = "";
            for (const name of ["loadstart", "loadedmetadata", "canplay", "playing", "waiting", "stalled", "error", "ended"]) {
              v.addEventListener(name, () => {
                if (last !== name) probe.events.push(name + "@" + ((performance.now() - began) / 1000).toFixed(1));
                last = name;
                if (name === "error") probe.error = v.error ? v.error.code + " " + (v.error.message || "") : "unknown";
              });
            }
            setInterval(() => {
              probe.time = Math.round(v.currentTime * 10) / 10;
              probe.readyState = v.readyState;
              probe.networkState = v.networkState;
              probe.width = v.videoWidth;
              probe.buffered = v.buffered.length ? Math.round(v.buffered.end(v.buffered.length - 1) * 10) / 10 : 0;
            }, 250);
            v.src = \(url);
            const started = v.play();
            if (started) started.catch(e => { probe.playError = String(e); });
            </script>
            """
        }
    }

    // MARK: WKNavigationDelegate

    public func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let serverTrust = space.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        let leaf = key.carries(serverTrust)
        trust.append(TrustQuestion(host: space.host, at: clock.now, proxyLeaf: leaf))
        return leaf ? (.useCredential, URLCredential(trust: serverTrust)) : (.performDefaultHandling, nil)
    }
}

/// A readable summary of the results.
public func describe(_ results: [CaseResult]) -> String {
    var lines: [String] = []
    for result in results {
        lines.append("== \(result.name) [\(result.proxied ? "proxy" : "direct")]")
        lines.append("   page: \(result.page)")
        guard result.proxied else { continue }
        lines.append("   proxy saw \(result.requests.count) request(s)")
        var groups: [String: Int] = [:]
        for request in result.requests {
            let path = URLComponents(string: request.url)?.path ?? request.url
            let ext = path.split(separator: ".").last.map(String.init) ?? "?"
            let agent = request.userAgent.map { String($0.prefix(24)) } ?? "no user agent"
            groups[".\(ext) | dest=\(request.destination ?? "-") | \(agent)", default: 0] += 1
        }
        for (group, count) in groups.sorted(by: { $0.key < $1.key }) {
            lines.append("     \(count) x \(group)")
        }
        for request in result.requests.prefix(8) {
            let name = request.url.split(separator: "/").suffix(2).joined(separator: "/")
            lines.append("     \(request.at)s \(request.method) \(name)\(request.range.map { " [\($0)]" } ?? "")")
        }
        let leafs = result.trust.filter(\.proxyLeaf).count
        let times = result.trust.map { "\($0.at)s" }.joined(separator: " ")
        lines.append("   trust questions to the web view: \(result.trust.count) (\(leafs) for the proxy's leaf) \(times)")
        lines.append("   connections to the proxy: \(result.tunnels.count)")
        for tunnel in result.tunnels {
            let end = tunnel.closed.map { "closed \($0)s by \(tunnel.closedBy ?? "?")" } ?? "open"
            lines.append("     \(tunnel.opened)s \(tunnel.authority) 407x\(tunnel.refusals) "
                + "\(tunnel.established ? "tunnel" : "no tunnel") up=\(tunnel.up) down=\(tunnel.down) \(end)")
        }
    }
    return lines.joined(separator: "\n")
}
