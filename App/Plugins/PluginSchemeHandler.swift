import Foundation
import WebKit
import UniformTypeIdentifiers
import DMRuntime

/// Serves one plugin's files at `ext://<host>/<path>`. Each running plugin gets its own handler
/// bound to its own folder, so a page can only ever load files from the plugin that owns it.
final class PluginSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "ext"

    /// Plugin pages connect only to their own origin: `/api/...` goes to the plugin's operation logic
    /// (plan section 6, the HTTP-shaped interface), which has the declared network permission.
    static let contentSecurityPolicy = [
        "default-src 'self' ext:",
        "script-src 'self' 'unsafe-inline' ext:",
        "style-src 'self' 'unsafe-inline' ext:",
        "img-src 'self' ext: data: blob:",
        "media-src 'self' ext: data: blob:",
        "font-src 'self' ext: data:",
        "connect-src 'self'",
        "frame-src 'none'",
        "form-action 'none'",
    ].joined(separator: "; ")

    /// Answers `/api/...`; nil for pages that have no operation logic to talk to.
    typealias API = @MainActor (PluginHTTPRequest) async -> PluginHTTPResponse

    private let root: URL
    private let api: API?
    /// `/api/...` requests still waiting for the operation logic; the page may stop them first.
    private var pending: Set<ObjectIdentifier> = []

    /// Every path goes to `api` (a daemon that serves its own pages), not only `/api/...`.
    private let allPaths: Bool

    init(root: URL, allPaths: Bool = false, api: API? = nil) {
        self.root = root.standardizedFileURL
        self.allPaths = allPaths
        self.api = api
    }

    static func isAPIPath(_ path: String) -> Bool { path == "/api" || path.hasPrefix("/api/") }

    /// A hostname for the plugin id, e.g. "builtin/hello" -> "builtin.hello".
    static func host(for pluginID: String) -> String {
        pluginID.lowercased().map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "." }
            .reduce(into: "") { $0.append($1) }
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        if let url = task.request.url, allPaths || Self.isAPIPath(url.path) {
            guard let api else {
                respond(task, status: 404, mime: "text/plain", data: Data("no operation logic".utf8))
                return
            }
            let id = ObjectIdentifier(task)
            pending.insert(id)
            let request = PluginHTTPRequest(method: task.request.httpMethod ?? "GET", path: url.path, query: url.query,
                                            headers: task.request.allHTTPHeaderFields ?? [:], body: Self.body(of: task.request))
            Task { @MainActor in
                let response = await api(request)
                // A request the page gave up on must not be answered.
                guard self.pending.remove(id) != nil else { return }
                self.respond(task, response)
            }
            return
        }
        guard let url = task.request.url, let file = resolve(url) else {
            respond(task, status: 404, mime: "text/plain", data: Data("not found".utf8))
            return
        }
        guard let data = try? Data(contentsOf: file) else {
            respond(task, status: 404, mime: "text/plain", data: Data("not found".utf8))
            return
        }
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        respond(task, status: 200, mime: mime, data: data)
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        pending.remove(ObjectIdentifier(task))
    }

    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            guard n > 0 else { break }
            data.append(buffer, count: n)
        }
        return data
    }

    private func respond(_ task: WKURLSchemeTask, _ answer: PluginHTTPResponse) {
        var headers = [String: String]()
        for (name, value) in answer.headers where !["content-length", "set-cookie", "content-security-policy"].contains(name) {
            headers[name] = value
        }
        headers["content-length"] = "\(answer.body.count)"
        headers["cache-control"] = headers["cache-control"] ?? "no-store"
        if headers["content-type"] == nil { headers["content-type"] = "application/octet-stream" }
        let response = HTTPURLResponse(url: task.request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1",
                                       headerFields: headers)!
        task.didReceive(response)
        task.didReceive(answer.body)
        task.didFinish()
    }

    /// Maps a URL path to a file inside the plugin folder; nil if it would escape it.
    private func resolve(_ url: URL) -> URL? {
        var path = url.path
        if path.isEmpty || path == "/" { path = "/index.html" }
        let file = root.appendingPathComponent(String(path.dropFirst())).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/") else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        return file
    }

    private func respond(_ task: WKURLSchemeTask, status: Int, mime: String, data: Data) {
        var headers = [
            "Content-Type": mime.hasPrefix("text/") ? "\(mime); charset=utf-8" : mime,
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-store",
        ]
        if mime == "text/html" { headers["Content-Security-Policy"] = Self.contentSecurityPolicy }
        let response = HTTPURLResponse(url: task.request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: headers)!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }
}
