// WebDownloadProbe: what the app can get hold of when a page starts a download that cannot simply
// be re-issued as a GET.
//
//   1. POST form: does the navigation action the app is asked about carry the form's content?
//   2. Can a script the app injects (isolated world) capture the content when the form is submitted?
//   3. data: link with the download attribute: does the app get the whole URL?
//   4. blob: URL made by the page: can an injected script read it?
//   5. blob: download: does WebKit write it to a file the app chooses (WKDownload)?
//
// On macOS:
//   swiftc -swift-version 5 Probe.swift main.swift -o /tmp/web-download-probe && /tmp/web-download-probe
// On an iOS simulator:
//   ./run-simulator.sh <simulator udid>

import Foundation
import WebKit

@MainActor
final class Probe: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKDownloadDelegate {
    static let world = WKContentWorld.world(name: "plugin")
    static let blobBytes = 300_000

    static let page = """
    <!doctype html><meta charset="utf-8"><title>forms</title>
    <form id="encoded" method="post" action="https://thirdparty.example/export">
      <input name="token" value="abc 123"><input name="\u{540D}\u{7A31}" value="\u{503C}&=">
      <button id="go" name="pressed" value="yes">go</button>
    </form>
    <form id="multipart" method="post" enctype="multipart/form-data" action="https://thirdparty.example/upload">
      <input name="token" value="abc 123">
    </form>
    <form id="scripted" method="post" action="https://thirdparty.example/scripted">
      <input name="token" value="set by script">
    </form>
    <a id="data" download="note.txt" href="data:text/plain;base64,aGVsbG8gZnJvbSBhIGRhdGEgVVJM">data</a>
    <script>
    const bytes = new Uint8Array(\(blobBytes));
    for (let i = 0; i < bytes.length; i++) bytes[i] = i % 251;
    const made = URL.createObjectURL(new Blob([bytes], { type: 'application/octet-stream' }));
    document.body.dataset.blob = made;
    const link = document.createElement('a');
    link.id = 'blob'; link.href = made; link.download = 'made-in-page.bin'; link.textContent = 'blob';
    document.body.appendChild(link);
    </script>
    """

    /// Reports what a form is about to send. Lives in the isolated world.
    static let watcher = """
    addEventListener('submit', event => {
      const form = event.target;
      let data;
      try { data = new FormData(form, event.submitter); } catch (error) { data = new FormData(form); }
      const pairs = [];
      for (const [name, value] of data) pairs.push([name, typeof value === 'string' ? value : '(file)']);
      window.webkit.messageHandlers.probe.postMessage({
        form: form.id, action: form.action, method: form.method, enctype: form.enctype,
        pairs, encoded: new URLSearchParams(data).toString(),
      });
    }, true);
    """

    var actions: [[String: Any]] = []
    var submits: [[String: Any]] = []
    var downloads: [String: Any] = [:]
    var destination: URL?
    var view: WKWebView!

    func run(attach: (WKWebView) -> Void) async throws -> [String: Any] {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let controller = configuration.userContentController
        controller.add(self, contentWorld: Self.world, name: "probe")
        controller.addUserScript(WKUserScript(source: Self.watcher, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: Self.world))
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: configuration)
        view.navigationDelegate = self
        attach(view)
        view.loadHTMLString(Self.page, baseURL: URL(string: "https://thirdparty.example/"))
        try await wait { self.actions.contains { ($0["url"] as? String) == "https://thirdparty.example/" } }
        try await Task.sleep(nanoseconds: 500_000_000)

        // 1 and 2: three ways a page sends a form.
        for script in ["document.getElementById('go').click()",
                       "document.getElementById('multipart').requestSubmit()",
                       "document.getElementById('scripted').submit()"] {
            let before = actions.count
            _ = try? await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
            try await wait(seconds: 5) { self.actions.count > before }
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        // 3: data: link.
        var before = actions.count
        _ = try? await view.callAsyncJavaScript("document.getElementById('data').click()", arguments: [:],
                                                in: nil, contentWorld: .page)
        try? await wait(seconds: 5) { self.actions.count > before }

        // 4: the injected script reads the page's blob.
        let read = try await view.callAsyncJavaScript("""
            const response = await fetch(document.body.dataset.blob);
            const bytes = new Uint8Array(await response.arrayBuffer());
            let sum = 0; for (const byte of bytes) sum += byte;
            return { bytes: bytes.length, sum, type: response.headers.get('content-type') };
            """, arguments: [:], in: nil, contentWorld: Self.world)

        // 5: WebKit downloads the blob to a file the app names.
        before = actions.count
        _ = try? await view.callAsyncJavaScript("document.getElementById('blob').click()", arguments: [:],
                                                in: nil, contentWorld: .page)
        try? await wait(seconds: 10) { self.downloads["finished"] != nil || self.downloads["failed"] != nil }
        if let destination { try? FileManager.default.removeItem(at: destination) }

        var expected = 0
        for index in 0..<Self.blobBytes { expected += index % 251 }
        return [
            "1. what the app is asked about (navigation actions)": Array(actions.dropFirst()),
            "2. what the injected script saw on submit": submits,
            "4. injected script reading the blob": read ?? "nil",
            "5. blob download through WKDownload": downloads,
            "expected blob": ["bytes": Self.blobBytes, "sum": expected],
        ]
    }

    // MARK: navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let request = action.request
        var record: [String: Any] = [
            "url": String((request.url?.absoluteString ?? "").prefix(80)),
            "urlLength": request.url?.absoluteString.count ?? 0,
            "method": request.httpMethod ?? "",
            "contentType": request.value(forHTTPHeaderField: "Content-Type") ?? "(none)",
            "shouldPerformDownload": action.shouldPerformDownload,
            "httpBody": request.httpBody.map { "\($0.count) bytes: \(String(data: $0.prefix(120), encoding: .utf8) ?? "(binary)")" } ?? "nil",
        ]
        if let stream = request.httpBodyStream {
            var body = Data()
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
            record["httpBodyStream"] = "\(body.count) bytes: \(String(data: body.prefix(120), encoding: .utf8) ?? "(binary)")"
        } else {
            record["httpBodyStream"] = "nil"
        }
        let scheme = request.url?.scheme ?? ""
        if scheme == "data", let url = request.url, let decoded = try? Data(contentsOf: url) {
            record["decodedByApp"] = String(data: decoded, encoding: .utf8) ?? "\(decoded.count) bytes"
        }
        actions.append(record)
        if request.url?.absoluteString == "https://thirdparty.example/" { decisionHandler(.allow) }
        else if scheme == "blob" { decisionHandler(.download) }
        else { decisionHandler(.cancel) }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        downloads["became download"] = true
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        downloads["suggestedFilename"] = suggestedFilename
        downloads["expectedLength"] = response.expectedContentLength
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString).bin")
        destination = url
        completionHandler(url)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let destination, let data = try? Data(contentsOf: destination) else {
            downloads["failed"] = "no file"
            return
        }
        downloads["written"] = ["bytes": data.count, "sum": data.reduce(0) { $0 + Int($1) }]
        downloads["finished"] = true
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloads["failed"] = error.localizedDescription
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any] { submits.append(body) }
    }

    func wait(seconds: Double = 15, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > end { throw NSError(domain: "probe", code: 1, userInfo: [NSLocalizedDescriptionKey: "timed out"]) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

func render(_ result: [String: Any]) -> String {
    let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    return data.flatMap { String(data: $0, encoding: .utf8) } ?? String(describing: result)
}
