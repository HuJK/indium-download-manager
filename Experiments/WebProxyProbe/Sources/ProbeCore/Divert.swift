import Foundation
import WebKit
import WebProxyKit

// The second question of this experiment: can the proxy turn a request that is already under way
// into a download, so that nothing is asked for twice, and what does the page see then?

public struct DivertReport: Codable, Sendable {
    var flows: [FlowResult]
    var pages: [PageResult]
}

struct FlowResult: Codable, Sendable {
    var name: String
    var outcome: Flow.Outcome
    /// The requests the test server got for it.
    var origin: [Origin.Hit]
}

struct PageResult: Codable, Sendable {
    struct Seen: Codable, Sendable {
        var method: String
        var path: String
        var destination: String?
        var mode: String?
        var user: String?
    }

    struct Saved: Codable, Sendable {
        var path: String
        var bytes: Int
        var correct: Bool
    }

    var trigger: String
    var reply: String
    /// The page that started it is still the page in the view.
    var stayed: Bool
    /// The page's own state afterwards, as JSON.
    var after: String
    var events: [String]
    var proxySaw: [Seen]
    var saved: [Saved]
    /// What the session on the proxy's side reported.
    var session: [String]
    var origin: [Origin.Hit]
}

/// What the page is told about a response the proxy keeps for itself.
enum Reply: String, CaseIterable, Sendable {
    /// 204 No Content.
    case noContent
    /// The response's own status and fields, then the connection breaks.
    case headThenBreak
    /// The response's own status and fields, then nothing more.
    case headThenHold
}

/// Stands where the proxy's decision would be: fetches the test site's requests itself, and a
/// response that says it is an attachment becomes a download task, while the page gets `reply`.
private final class Diverter: NSObject, WebProxyHandler, URLSessionDataDelegate, URLSessionDownloadDelegate,
    @unchecked Sendable {
    static let host = "site.probe.example"

    private final class Pending {
        var head: CheckedContinuation<WebProxyAnswer?, Never>?
        var body: AsyncThrowingStream<Data, any Error>.Continuation?
    }

    private let origin: Origin
    private let lock = NSLock()
    private var reply = Reply.noContent
    private var session: URLSession!
    private var pending: [Int: Pending] = [:]
    private var held: [AsyncThrowingStream<Data, any Error>.Continuation] = []
    private var seen: [PageResult.Seen] = []
    private var saved: [PageResult.Saved] = []
    private var notes: [String] = []

    init(origin: Origin) {
        self.origin = origin
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func stop() { session.invalidateAndCancel() }

    func begin(_ reply: Reply) {
        lock.withLock {
            self.reply = reply
            seen.removeAll()
            saved.removeAll()
            notes.removeAll()
        }
    }

    /// Ends the case: what the proxy saw and saved.
    func end() -> (seen: [PageResult.Seen], saved: [PageResult.Saved], notes: [String]) {
        lock.withLock {
            held.forEach { $0.finish() }
            held.removeAll()
            return (seen, saved, notes)
        }
    }

    var savedCount: Int { lock.withLock { saved.count } }

    static let page = """
    <!doctype html><meta charset="utf-8"><title>page-1</title>
    <a id="link" href="/file.bin">file</a>
    <form id="form" method="post" action="/export"><input name="token" value="abc 123"></form>
    <script>
    window.marker = 'page-1';
    window.result = {};
    function go(kind) {
      if (kind === 'link') document.getElementById('link').click();
      if (kind === 'form') document.getElementById('form').submit();
      if (kind === 'fetch') {
        fetch('/file.bin').then(async r => {
          window.result.status = r.status;
          window.result.ok = r.ok;
          const blob = await r.blob();
          window.result.blobBytes = blob.size;
        }).catch(e => { window.result.error = String(e); });
      }
      if (kind === 'text') {
        fetch('/hello.txt').then(r => r.text()).then(t => { window.result.text = t; })
          .catch(e => { window.result.error = String(e); });
      }
    }
    </script>
    """

    // MARK: WebProxyHandler

    func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? {
        guard let url = URL(string: request.url), url.host == Self.host else { return nil }
        func field(_ name: String) -> String? {
            request.fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        let path = url.path.isEmpty ? "/" : url.path
        let method = request.method.uppercased()
        lock.withLock {
            seen.append(.init(method: method, path: path, destination: field("Sec-Fetch-Dest"),
                              mode: field("Sec-Fetch-Mode"), user: field("Sec-Fetch-User")))
        }
        switch (method, path) {
        case ("GET", "/"):
            return WebProxyAnswer(status: 200, fields: [.init("Content-Type", "text/html; charset=utf-8")],
                                  body: Self.stream([Data(Self.page.utf8)]))
        case ("POST", "/export"):
            // The handler is not given a request's body, so nothing goes to the test server here:
            // this case is about what the page does. The transfer itself is in the flows.
            return taken(status: 200, fields: [.init("Content-Type", "application/octet-stream"),
                                               .init("Content-Disposition", "attachment; filename=\"export.bin\"")])
        case ("GET", "/file.bin"), ("GET", "/hello.txt"):
            return await withCheckedContinuation { (head: CheckedContinuation<WebProxyAnswer?, Never>) in
                let task = session.dataTask(with: origin.url(path))
                let entry = Pending()
                entry.head = head
                lock.withLock { pending[task.taskIdentifier] = entry }
                task.resume()
            }
        default:
            return WebProxyAnswer(status: 404, fields: [], body: Self.stream([]))
        }
    }

    func proceed(_ request: WebProxyRequest, certificate: Data, error: Int) async -> Bool { false }

    private static func stream(_ pieces: [Data], failing: Bool = false) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { continuation in
            pieces.forEach { continuation.yield($0) }
            continuation.finish(throwing: failing ? URLError(.networkConnectionLost) : nil)
        }
    }

    /// What the page gets for a response that became a download.
    private func taken(status: Int, fields: [WebProxyHead.Field]) -> WebProxyAnswer {
        switch lock.withLock({ reply }) {
        case .noContent:
            return WebProxyAnswer(status: 204, fields: [], body: Self.stream([]))
        case .headThenBreak:
            return WebProxyAnswer(status: status, fields: fields, body: Self.stream([], failing: true))
        case .headThenHold:
            let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            lock.withLock { held.append(continuation) }
            return WebProxyAnswer(status: status, fields: fields, body: stream)
        }
    }

    // MARK: URLSession

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let entry = lock.withLock({ pending[dataTask.taskIdentifier] }), let http = response as? HTTPURLResponse else {
            return completionHandler(.cancel)
        }
        var fields: [WebProxyHead.Field] = []
        for name in ["Content-Type", "Content-Disposition"] {
            if let value = http.value(forHTTPHeaderField: name) { fields.append(.init(name, value)) }
        }
        let head = entry.head
        entry.head = nil
        if (http.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased().hasPrefix("attachment") {
            // The decision point: the same response goes on into a file, and the page gets the reply.
            completionHandler(.becomeDownload)
            head?.resume(returning: taken(status: http.statusCode, fields: fields))
        } else {
            let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            entry.body = continuation
            completionHandler(.allow)
            head?.resume(returning: WebProxyAnswer(status: http.statusCode, fields: fields, body: stream))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { pending[dataTask.taskIdentifier] }?.body?.yield(data)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didBecome downloadTask: URLSessionDownloadTask) {
        lock.withLock { notes.append("became a download: \(downloadTask.originalRequest?.url?.path ?? "?")") }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let data = (try? Data(contentsOf: location)) ?? Data()
        let entry = PageResult.Saved(path: downloadTask.originalRequest?.url?.path ?? "?", bytes: data.count,
                                     correct: data == Origin.content)
        lock.withLock { saved.append(entry) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            lock.withLock {
                notes.append("\(type(of: task)) ended: \((error as NSError).domain) \((error as NSError).code)")
            }
        }
        guard let entry = lock.withLock({ pending.removeValue(forKey: task.taskIdentifier) }) else { return }
        entry.head?.resume(returning: nil)
        entry.head = nil
        entry.body?.finish(throwing: error)
    }
}

/// Runs both halves and reports.
@MainActor
public final class DivertProbe: NSObject, WKNavigationDelegate {
    public var attach: (WKWebView) -> Void = { _ in }
    public var detach: (WKWebView) -> Void = { _ in }
    public var progress: (String) -> Void = { _ in }

    private var key: WebProxyKey?
    private var events: [String] = []

    public override init() { super.init() }

    public func run() async throws -> DivertReport {
        let origin = Origin()
        try await origin.start()
        defer { origin.stop() }
        var flows: [FlowResult] = []
        let form = Data("token=abc+123&name=%E5%80%BC".utf8)
        let cases: [(String, Flow)] = [
            ("GET, taken over at the response head",
             Flow(url: origin.url("/file.bin"), expected: Origin.content)),
            ("POST with a body, taken over at the response head",
             Flow(url: origin.url("/export"), method: "POST", body: form, expected: Origin.content)),
            ("GET, taken over, then handed to another foreground session",
             Flow(url: origin.url("/file.bin"), expected: Origin.content, handOver: .foreground)),
            ("GET, taken over, then handed to a background session",
             Flow(url: origin.url("/file.bin"), expected: Origin.content, handOver: .background)),
            ("POST with a body, taken over, then handed to a background session",
             Flow(url: origin.url("/export"), method: "POST", body: form, expected: Origin.content, handOver: .background)),
            ("POST with a body, a background download task from the start",
             Flow(url: origin.url("/export"), method: "POST", body: form, expected: Origin.content, direct: .background)),
        ]
        for (name, flow) in cases {
            progress(name)
            _ = origin.take()
            flow.start()
            let outcome = await flow.waitDone()
            try? await Task.sleep(for: .milliseconds(200))
            flows.append(FlowResult(name: name, outcome: outcome, origin: origin.take()))
        }

        let name = "GET kept as a data task and written by the app, the rest by a background session with the app's own Range"
        progress(name)
        _ = origin.take()
        let splice = Splice(url: origin.url("/file.bin"), expected: Origin.content)
        splice.start()
        let joined = await splice.waitDone()
        try? await Task.sleep(for: .milliseconds(200))
        flows.append(FlowResult(name: name, outcome: joined, origin: origin.take()))

        let key = try WebProxyKey()
        self.key = key
        let diverter = Diverter(origin: origin)
        let server = WebProxyServer(key: key, credential: WebProxyCredential(), handler: diverter)
        try await server.start()
        defer {
            server.stop()
            diverter.stop()
        }
        var pages: [PageResult] = []
        pages.append(await page("text", .noContent, diverter, server, origin))
        for reply in Reply.allCases {
            for trigger in ["link", "form", "fetch"] {
                pages.append(await page(trigger, reply, diverter, server, origin))
            }
        }
        return DivertReport(flows: flows, pages: pages)
    }

    private func page(_ trigger: String, _ reply: Reply, _ diverter: Diverter, _ server: WebProxyServer,
                      _ origin: Origin) async -> PageResult {
        progress("page: \(trigger), \(reply.rawValue)")
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [server.configuration(uid: 0)]
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: configuration)
        view.navigationDelegate = self
        attach(view)
        diverter.begin(reply)
        _ = origin.take()
        events = []
        view.load(URLRequest(url: URL(string: "https://\(Diverter.host)/")!))
        await wait(10) { self.events.contains { $0.hasPrefix("finished") || $0.hasPrefix("failed") } }
        events.append("--- trigger ---")
        _ = try? await view.evaluateJavaScript("go('\(trigger)'); null")
        // A taken-over GET is done when its file is; the rest has nothing to wait for.
        if trigger == "link" || trigger == "fetch" {
            await wait(15) { diverter.savedCount > 0 }
        }
        try? await Task.sleep(for: .seconds(2))
        let script = """
        JSON.stringify({ marker: window.marker || null, title: document.title, href: location.href,
                         result: window.result || null,
                         text: document.body ? document.body.innerText.slice(0, 60) : null })
        """
        let after = (try? await view.evaluateJavaScript(script)) as? String ?? "{}"
        let record = diverter.end()
        view.stopLoading()
        detach(view)
        try? await Task.sleep(for: .milliseconds(300))
        return PageResult(trigger: trigger, reply: reply.rawValue, stayed: after.contains("\"marker\":\"page-1\""),
                          after: after, events: events, proxySaw: record.seen, saved: record.saved, session: record.notes,
                          origin: origin.take())
    }

    private func wait(_ seconds: Double, until ready: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !ready() {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: WKNavigationDelegate

    public func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
              key?.carries(trust) == true else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let request = navigationAction.request
        events.append("action \(request.httpMethod ?? "?") \(request.url?.path ?? "?") body=\(request.httpBody?.count ?? 0)")
        decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let http = navigationResponse.response as? HTTPURLResponse
        let attachment = (http?.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased().hasPrefix("attachment")
        let show = navigationResponse.canShowMIMEType && !attachment
        events.append("response \(http?.statusCode ?? 0) \(navigationResponse.response.mimeType ?? "?") "
            + "canShow=\(navigationResponse.canShowMIMEType) attachment=\(attachment) -> \(show ? "allow" : "cancel")")
        // What the app does today with a response it will not show.
        decisionHandler(show ? .allow : .cancel)
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        events.append("committed \(webView.url?.path ?? "?")")
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        events.append("finished \(webView.url?.path ?? "?")")
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        events.append("failed \((error as NSError).domain) \((error as NSError).code)")
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                        withError error: any Error) {
        events.append("failed before commit \((error as NSError).domain) \((error as NSError).code)")
    }
}

/// A readable summary of the report.
public func describe(_ report: DivertReport) -> String {
    var lines = ["== a request turned into a download =="]
    for flow in report.flows {
        let outcome = flow.outcome
        lines.append("")
        lines.append(flow.name)
        lines.append("  status \(outcome.status), became a download: \(outcome.becameDownload), "
            + "file \(outcome.fileBytes) bytes, correct: \(outcome.fileCorrect)")
        if let at = outcome.interruptedAtBytes {
            lines.append("  interrupted at \(at) bytes, resume data: \(outcome.resumeDataBytes.map { "\($0) bytes" } ?? "none"), "
                + "handed to: \(outcome.handedTo ?? "-"), resumed at: \(outcome.resumedAtOffset.map(String.init) ?? "-")")
        }
        if let error = outcome.error { lines.append("  error: \(error)") }
        for hit in flow.origin {
            lines.append("  server got: \(hit.method) \(hit.path) body \(hit.bodyBytes) bytes"
                + (hit.range.map { ", Range \($0)" } ?? "") + (hit.ifRange.map { ", If-Range \($0)" } ?? ""))
        }
    }
    lines.append("")
    lines.append("== what the page sees ==")
    for page in report.pages {
        lines.append("")
        lines.append("\(page.trigger), reply \(page.reply): the page \(page.stayed ? "stayed" : "DID NOT stay")")
        lines.append("  page afterwards: \(page.after)")
        for seen in page.proxySaw where seen.path != "/" {
            lines.append("  proxy saw: \(seen.method) \(seen.path) dest=\(seen.destination ?? "-") "
                + "mode=\(seen.mode ?? "-") user=\(seen.user ?? "-")")
        }
        for saved in page.saved {
            lines.append("  saved by the proxy's side: \(saved.path) \(saved.bytes) bytes, correct: \(saved.correct)")
        }
        if !page.session.isEmpty { lines.append("  session: " + page.session.joined(separator: " | ")) }
        for hit in page.origin {
            lines.append("  server got: \(hit.method) \(hit.path)")
        }
        lines.append("  events: " + page.events.joined(separator: " | "))
    }
    return lines.joined(separator: "\n")
}
