// WebViewIsolationProbe: checks the WebKit properties that the plugin GUI design relies on.
//
//   A. A third-party page cannot reach a script the app injects into an isolated content world,
//      nor the message handler registered for that world, and cannot fool it by patching the DOM
//      prototypes of its own world.
//   B. A plugin's own page, served from a custom scheme with a strict Content-Security-Policy,
//      does not run script that arrives inside data (inline handlers, <script>, eval) and cannot
//      connect to the network by itself.
//   C. Two data stores made with WKWebsiteDataStore(forIdentifier:) do not share cookies.
//   D. A plugin page can use plain HTTP calls (POST with a body, a streamed response, server-sent
//      events) against its own custom-scheme origin, answered by the app with no listening port.
//
// Runs on macOS (same WebKit engine as iOS). Build and run:
//   swiftc -swift-version 5 main.swift -o /tmp/isolation-probe && /tmp/isolation-probe

import AppKit
import WebKit

@MainActor
final class Probe: NSObject, WKScriptMessageHandlerWithReply, WKURLSchemeHandler {
    var messages: [(handler: String, world: String, body: Any)] = []

    // MARK: A. third-party page and the app's script in another world

    static let pluginWorld = WKContentWorld.world(name: "plugin")

    static let hostilePage = """
    <!doctype html><title>real title</title><p id="x">real text</p>
    <script>
    window.pageGlobal = "page";
    Document.prototype.querySelector = function () { return { textContent: "HIJACKED" }; };
    Object.defineProperty(Node.prototype, "textContent", { get() { return "HIJACKED" } });
    window.JSON.stringify = () => '"HIJACKED"';
    window.pageSees = {
      webkit: typeof window.webkit,
      handler: !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.bridge),
      pluginSecret: typeof window.pluginSecret,
    };
    try { window.webkit.messageHandlers.bridge.postMessage("from the page"); window.pageSees.posted = true; }
    catch (error) { window.pageSees.posted = false; }
    </script>
    """

    static let injectedAtStart = "window.pluginSecret = 'S';"
    static let injectedAtEnd = """
    window.webkit.messageHandlers.bridge.postMessage({
      text: document.querySelector('#x').textContent,
      title: document.title,
      pageGlobal: typeof window.pageGlobal,
      secret: window.pluginSecret,
      json: JSON.stringify({ ok: true }),
    });
    """

    func runA(in window: NSWindow) async throws -> [String: Any] {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let controller = configuration.userContentController
        controller.addScriptMessageHandler(self, contentWorld: Self.pluginWorld, name: "bridge")
        controller.addUserScript(WKUserScript(source: Self.injectedAtStart, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: Self.pluginWorld))
        controller.addUserScript(WKUserScript(source: Self.injectedAtEnd, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: Self.pluginWorld))
        let view = WKWebView(frame: window.contentView!.bounds, configuration: configuration)
        window.contentView = view
        view.loadHTMLString(Self.hostilePage, baseURL: URL(string: "https://thirdparty.example/"))
        try await wait { self.messages.contains { $0.handler == "bridge" } }
        try await Task.sleep(nanoseconds: 300_000_000)
        // The page replaced JSON.stringify in its own world, so read its record field by field.
        var page: [String: Any] = [:]
        for key in ["webkit", "handler", "pluginSecret", "posted"] {
            page[key] = try await view.callAsyncJavaScript("return window.pageSees[key]", arguments: ["key": key],
                                                           in: nil, contentWorld: .page)
        }
        let fromApp = try await view.callAsyncJavaScript(
            "return [document.querySelector('#x').textContent, typeof window.pageGlobal]",
            arguments: [:], in: nil, contentWorld: Self.pluginWorld)
        return [
            "page world sees": page,
            "plugin world reported": messages.filter { $0.handler == "bridge" }.map { ["world": $0.world, "body": $0.body] },
            "app call into plugin world": fromApp ?? "nil",
        ]
    }

    // MARK: B. plugin page under a strict policy

    static let policy = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; "
        + "connect-src 'none'; frame-src 'none'; base-uri 'none'; form-action 'none'"

    static let pluginFiles: [String: (type: String, body: String)] = [
        "/index.html": ("text/html", "<!doctype html><title>plugin</title><ul id=\"list\"></ul><script src=\"app.js\"></script>"),
        "/app.js": ("text/javascript", """
        (async () => {
          const out = {};
          // Text that came from a third-party page, used carelessly by the plugin's page.
          const hostile = '<img src="data:image/gif;base64,R0lGODlhAQABAAAAACwAAAAAAQABAAACADs=" '
            + 'onload="window.pwned=\\'onload\\'" onerror="window.pwned=\\'onerror\\'">'
            + '<a id="link" href="javascript:window.pwned=\\'href\\'">x</a>';
          document.getElementById('list').innerHTML = hostile;
          const script = document.createElement('script');
          script.textContent = "window.pwned = 'script element'";
          document.body.appendChild(script);
          document.getElementById('link').click();
          await new Promise(resolve => setTimeout(resolve, 400));
          out.dataRanAsScript = window.pwned === undefined ? 'no' : String(window.pwned);
          try { out.eval = String(eval('1+1')); } catch (error) { out.eval = 'blocked'; }
          try { await fetch('https://example.com/'); out.fetch = 'allowed'; } catch (error) { out.fetch = 'blocked'; }
          out.imageRequest = await new Promise(resolve => {
            const image = new Image();
            image.onload = () => resolve('allowed');
            image.onerror = () => resolve('blocked');
            image.src = 'https://www.apple.com/favicon.ico';
          });
          try { out.bridgeReply = await window.webkit.messageHandlers.plugin.postMessage({ call: 'ping' }); }
          catch (error) { out.bridgeReply = 'error ' + error; }
          window.webkit.messageHandlers.plugin.postMessage({ report: out });
        })();
        """),
    ]

    func runB(in window: NSWindow) async throws -> Any {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(self, forURLScheme: "plugin-ui")
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "plugin")
        let view = WKWebView(frame: window.contentView!.bounds, configuration: configuration)
        window.contentView = view
        view.load(URLRequest(url: URL(string: "plugin-ui://demo/index.html")!))
        func report() -> Any? {
            messages.compactMap { ($0.handler == "plugin" ? ($0.body as? [String: Any])?["report"] : nil) }.first
        }
        try await wait { report() != nil }
        return report()!
    }

    // MARK: D. HTTP-style calls answered by the app

    static let callPolicy = "default-src 'none'; script-src 'self'; connect-src 'self'"

    static let callFiles: [String: (type: String, body: String)] = [
        "/d.html": ("text/html", "<!doctype html><title>calls</title><script src=\"d.js\"></script>"),
        "/d.js": ("text/javascript; charset=utf-8", """
        (async () => {
          const out = {};
          try {
            const response = await fetch('/api/echo', { method: 'POST',
              headers: { 'Content-Type': 'application/json', 'X-Test': '1' }, body: JSON.stringify({ hello: '\\u4E16\\u754C' }) });
            out.post = await response.json();
          } catch (error) { out.post = 'failed: ' + error; }
          try {
            const response = await fetch('/api/stream');
            const reader = response.body.getReader(), start = performance.now(), marks = [];
            for (;;) {
              const { done, value } = await reader.read();
              if (done) break;
              marks.push(Math.round(performance.now() - start) + 'ms ' + value.length + 'B');
            }
            out.stream = marks;
          } catch (error) { out.stream = 'failed: ' + error; }
          out.events = await new Promise(resolve => {
            const got = [];
            try {
              const source = new EventSource('/api/events');
              source.onmessage = event => { got.push(event.data); if (got.length === 2) { source.close(); resolve(got); } };
              source.onerror = () => { source.close(); resolve('error after ' + got.length + ' events'); };
              setTimeout(() => { source.close(); resolve('timeout after ' + got.length + ' events'); }, 5000);
            } catch (error) { resolve('threw: ' + error); }
          });
          try { new WebSocket('plugin-ui://demo/socket'); out.websocket = 'constructed'; }
          catch (error) { out.websocket = 'refused: ' + error.name; }
          window.webkit.messageHandlers.plugin.postMessage({ report: out });
        })();
        """),
    ]

    func runD(in window: NSWindow) async throws -> Any {
        messages.removeAll()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(self, forURLScheme: "plugin-ui")
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "plugin")
        let view = WKWebView(frame: window.contentView!.bounds, configuration: configuration)
        window.contentView = view
        view.load(URLRequest(url: URL(string: "plugin-ui://demo/d.html")!))
        func report() -> Any? {
            messages.compactMap { ($0.handler == "plugin" ? ($0.body as? [String: Any])?["report"] : nil) }.first
        }
        try await wait { report() != nil }
        return report()!
    }

    /// Answers /api/... like a plugin's logic would. Returns false for other paths.
    private var stopped = Set<ObjectIdentifier>()

    private func answerCall(_ task: WKURLSchemeTask) -> Bool {
        let request = task.request, url = request.url!
        func head(_ type: String) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": type, "Cache-Control": "no-store"])!
        }
        func later(_ delay: Double, _ work: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if !self.stopped.contains(ObjectIdentifier(task)) { work() }
            }
        }
        switch url.path {
        case "/api/echo":
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    body.append(buffer, count: count)
                }
                stream.close()
            }
            let answer: [String: Any] = [
                "method": request.httpMethod ?? "", "bodyBytes": body.count,
                "body": String(data: body, encoding: .utf8) ?? "", "header": request.value(forHTTPHeaderField: "X-Test") ?? "missing",
            ]
            task.didReceive(head("application/json"))
            task.didReceive(try! JSONSerialization.data(withJSONObject: answer))
            task.didFinish()
        case "/api/stream":
            task.didReceive(head("application/octet-stream"))
            task.didReceive(Data(repeating: 1, count: 2048))
            later(0.5) { task.didReceive(Data(repeating: 2, count: 2048)) }
            later(1.0) { task.didReceive(Data(repeating: 3, count: 2048)); task.didFinish() }
        case "/api/events":
            task.didReceive(head("text/event-stream"))
            task.didReceive(Data("data: first\n\n".utf8))
            later(0.5) { task.didReceive(Data("data: second\n\n".utf8)) }
            later(3.0) { task.didFinish() }
        default:
            return false
        }
        return true
    }

    // MARK: C. cookie jars

    func runC() async throws -> [String: Any] {
        let first = UUID(), second = UUID()
        var result = try await compareJars(first, second)
        // Leave nothing behind: delete every identified store this program has made (also on earlier runs).
        try await Task.sleep(nanoseconds: 500_000_000)
        var removed = 0, failures: [String] = []
        for identifier in await WKWebsiteDataStore.allDataStoreIdentifiers {
            do { try await WKWebsiteDataStore.remove(forIdentifier: identifier); removed += 1 }
            catch { failures.append(error.localizedDescription) }
        }
        result["stores removed afterwards"] = removed
        if !failures.isEmpty { result["stores not removed"] = failures }
        return result
    }

    private func compareJars(_ first: UUID, _ second: UUID) async throws -> [String: Any] {
        let a = WKWebsiteDataStore(forIdentifier: first), b = WKWebsiteDataStore(forIdentifier: second)
        let cookie = HTTPCookie(properties: [.name: "session", .value: "secret", .domain: "site.example", .path: "/",
                                             .secure: true])!
        await a.httpCookieStore.setCookie(cookie)
        let inA = await a.httpCookieStore.allCookies().map(\.name)
        let inB = await b.httpCookieStore.allCookies().map(\.name)
        let inDefault = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            .filter { $0.domain == "site.example" }.map(\.name)
        return ["jar A": inA, "jar B": inB, "default jar, site.example": inDefault]
    }

    // MARK: plumbing

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        messages.append((message.name, message.world.name ?? "page", message.body))
        replyHandler("pong", nil)
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let url = task.request.url!
        if answerCall(task) { return }
        let policy = Self.callFiles[url.path] != nil ? Self.callPolicy : Self.policy
        guard let file = Self.pluginFiles[url.path] ?? Self.callFiles[url.path] else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let data = Data(file.body.utf8)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": file.type, "Content-Length": String(data.count),
            "Content-Security-Policy": policy,
        ])!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        stopped.insert(ObjectIdentifier(task))
    }

    func wait(seconds: Double = 15, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > end { throw NSError(domain: "probe", code: 1, userInfo: [NSLocalizedDescriptionKey: "timed out"]) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

func show(_ title: String, _ value: Any) {
    let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]))
    print("== \(title)\n\(data.flatMap { String(data: $0, encoding: .utf8) } ?? String(describing: value))\n")
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
Task { @MainActor in
    let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 320, height: 240), styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.title = "isolation probe"
    window.orderFrontRegardless()
    let probe = Probe()
    let only = CommandLine.arguments.dropFirst().first
    do {
        if only == nil || only == "A" { show("A. third-party page and the injected script", try await probe.runA(in: window)) }
        if only == nil || only == "B" { show("B. plugin page under a strict policy", try await probe.runB(in: window)) }
        if only == nil || only == "C" { show("C. cookie jars", try await probe.runC()) }
        if only == nil || only == "D" { show("D. HTTP-style calls answered by the app", try await probe.runD(in: window)) }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("failed: \(error)\n".utf8))
        exit(1)
    }
}
application.run()
