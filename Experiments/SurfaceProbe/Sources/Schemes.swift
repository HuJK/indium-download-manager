import UIKit
import WebKit

func mimeType(_ ext: String) -> String {
    switch ext {
    case "html": return "text/html; charset=utf-8"
    case "js": return "text/javascript; charset=utf-8"
    case "css": return "text/css; charset=utf-8"
    case "png": return "image/png"
    case "jpg", "jpeg": return "image/jpeg"
    case "json": return "application/json"
    default: return "application/octet-stream"
    }
}

func requestBody(_ r: URLRequest) -> Data {
    if let b = r.httpBody { return b }
    guard let stream = r.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var out = Data()
    var buffer = [UInt8](repeating: 0, count: 16384)
    while stream.hasBytesAvailable {
        let n = stream.read(&buffer, maxLength: buffer.count)
        if n <= 0 { break }
        out.append(buffer, count: n)
    }
    return out
}

class BaseSchemeHandler: NSObject, WKURLSchemeHandler {
    var live = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        live.insert(ObjectIdentifier(task))
        handle(webView, task)
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        live.remove(ObjectIdentifier(task))
        stopped(task)
    }

    func handle(_ webView: WKWebView, _ task: WKURLSchemeTask) {}
    func stopped(_ task: WKURLSchemeTask) {}

    func isLive(_ task: WKURLSchemeTask) -> Bool { live.contains(ObjectIdentifier(task)) }

    func head(_ task: WKURLSchemeTask, status: Int = 200, headers: [String: String]) {
        guard isLive(task), let url = task.request.url else { return }
        task.didReceive(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }

    func chunk(_ task: WKURLSchemeTask, _ data: Data) {
        guard isLive(task) else { return }
        task.didReceive(data)
    }

    func finish(_ task: WKURLSchemeTask) {
        guard isLive(task) else { return }
        task.didFinish()
        live.remove(ObjectIdentifier(task))
    }

    func respond(_ task: WKURLSchemeTask, status: Int = 200, type: String, data: Data, headers: [String: String] = [:]) {
        var h = headers
        h["Content-Type"] = type
        h["Content-Length"] = "\(data.count)"
        h["Cache-Control"] = "no-store"
        head(task, status: status, headers: h)
        chunk(task, data)
        finish(task)
    }

    func respondJSON(_ task: WKURLSchemeTask, _ value: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: Recorder.shared.clean(value))) ?? Data("{}".utf8)
        respond(task, type: "application/json", data: data)
    }
}

// ext://browser-download/... : the plugin's own UI page and its /api/... requests.
final class UISchemeHandler: BaseSchemeHandler {
    weak var vc: ProbeViewController?
    let root: URL
    private var streams: [ObjectIdentifier: WKURLSchemeTask] = [:]
    // Strict CSP like the design: only scripts from the package, only the own origin.
    let csp = "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'"

    init(root: URL) { self.root = root }

    override func handle(_ webView: WKWebView, _ task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let path = url.path
        if path == "/api/events" {
            streams[ObjectIdentifier(task)] = task
            head(task, headers: ["Content-Type": "application/x-ndjson", "Cache-Control": "no-store"])
            MainActor.assumeIsolated { vc?.eventsOpened() }
            return
        }
        if path.hasPrefix("/api/") {
            let body = requestBody(task.request)
            MainActor.assumeIsolated { vc?.handleAPI(task: task, url: url, body: body) }
            return
        }
        var rel = path
        if rel.hasPrefix("/ui/") { rel.removeFirst(4) } else if rel.hasPrefix("/") { rel.removeFirst() }
        let file = root.appendingPathComponent(rel)
        guard let data = try? Data(contentsOf: file) else {
            respond(task, status: 404, type: "text/plain", data: Data("not found".utf8))
            return
        }
        respond(task, type: mimeType(file.pathExtension), data: data, headers: ["Content-Security-Policy": csp])
    }

    override func stopped(_ task: WKURLSchemeTask) {
        streams.removeValue(forKey: ObjectIdentifier(task))
    }

    var streamCount: Int { streams.count }

    func push(_ line: String) {
        let data = Data((line + "\n").utf8)
        for task in streams.values { chunk(task, data) }
    }
}

// probe://a.test/... and probe://b.test/... : the "third-party" test sites shown in tabs.
final class PageSchemeHandler: BaseSchemeHandler {
    let root: URL
    var echoLog: [[String: Any]] = []

    init(root: URL) { self.root = root }

    static func png(color: UIColor, size: CGFloat = 32, label: String = "") -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).pngData { ctx in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: size, height: size), cornerRadius: size / 5).fill()
            if !label.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: size * 0.55),
                                                            .foregroundColor: UIColor.white]
                let s = NSAttributedString(string: label, attributes: attrs)
                let b = s.size()
                s.draw(at: CGPoint(x: (size - b.width) / 2, y: (size - b.height) / 2))
            }
        }
    }

    override func handle(_ webView: WKWebView, _ task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let host = url.host ?? ""
        let path = url.path
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func q(_ name: String) -> String? { query.first { $0.name == name }?.value }

        switch path {
        case "/echo":
            let body = requestBody(task.request)
            let text = String(data: body, encoding: .utf8) ?? "<\(body.count) bytes>"
            let entry: [String: Any] = ["url": url.absoluteString, "method": task.request.httpMethod ?? "",
                                        "bodyBytes": body.count, "body": text,
                                        "httpBodyNil": task.request.httpBody == nil,
                                        "streamNil": task.request.httpBodyStream == nil,
                                        "contentType": task.request.value(forHTTPHeaderField: "Content-Type") ?? "",
                                        "t": nowMs()]
            echoLog.append(entry)
            Recorder.shared.log("echo", entry)
            let esc = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            let html = """
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><title>echo \(task.request.httpMethod ?? "")</title>
            <body style="font:16px -apple-system;padding:16px;background:#eef7ee"><h3>echo</h3>
            <p>method: <b id="method">\(task.request.httpMethod ?? "")</b></p><p>body: <code id="body">\(esc)</code></p>
            <p>opener: <span id="opener"></span></p><button id="close" onclick="window.close()">window.close()</button>
            <script>document.getElementById('opener').textContent = window.opener ? 'yes' : 'no';</script></body>
            """
            respond(task, type: mimeType("html"), data: Data(html.utf8))
        case "/favicon.png", "/favicon.ico":
            let color: UIColor = host.hasPrefix("a") ? .systemIndigo : .systemTeal
            respond(task, type: "image/png", data: Self.png(color: color, label: String(host.prefix(1)).uppercased()))
        case "/color":
            let c = q("c") ?? "88aaff"
            let name = q("n") ?? c
            let html = """
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><title>\(name)</title>
            <link rel="icon" href="/favicon.png"><body style="margin:0;background:#\(c);height:100vh;font:600 28px -apple-system;
            display:flex;align-items:center;justify-content:center;color:#fff">\(name)</body>
            """
            respond(task, type: mimeType("html"), data: Data(html.utf8))
        case "/slow.html":
            // Streams the document in parts and refers to images that arrive late, to see progress events.
            head(task, headers: ["Content-Type": mimeType("html"), "Cache-Control": "no-store"])
            let parts = 6
            for i in 0..<parts {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.25) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        var s = ""
                        if i == 0 {
                            s = "<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'><title>slow page</title><link rel=icon href='/favicon.png'><body style='font:16px -apple-system;padding:16px'><h2>slow</h2>"
                        }
                        s += "<p>part \(i)</p>"
                        for j in 0..<2 { s += "<img width=60 height=60 src='/slowimg?i=\(i * 2 + j)'>" }
                        if i == parts - 1 { s += "<script>document.title='slow page done'</script></body>" }
                        self.chunk(task, Data(s.utf8))
                        if i == parts - 1 { self.finish(task) }
                    }
                }
            }
        case "/slowimg":
            let i = Double(q("i") ?? "0") ?? 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1 + i * 0.08) { [weak self] in
                MainActor.assumeIsolated {
                    self?.respond(task, type: "image/png", data: Self.png(color: .systemOrange, size: 60, label: "\(Int(i))"))
                }
            }
        default:
            var rel = path
            if rel.hasPrefix("/") { rel.removeFirst() }
            if rel.isEmpty { rel = "home.html" }
            let file = root.appendingPathComponent(rel)
            guard let data = try? Data(contentsOf: file) else {
                respond(task, status: 404, type: "text/plain", data: Data("not found".utf8))
                return
            }
            respond(task, type: mimeType(file.pathExtension), data: data)
        }
    }
}
