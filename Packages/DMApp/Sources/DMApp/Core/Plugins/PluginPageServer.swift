import DMRuntime
import DMWeb
import Foundation

/// Serves one plugin's files at `ext://<host>/<path>`. Each page gets its own server bound to its plugin's folder, so it can
/// only ever load files from the plugin that owns it.
@MainActor
final class PluginPageServer: PageServer {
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

    func respond(to request: PluginHTTPRequest) async -> PluginHTTPResponse {
        if allPaths || Self.isAPIPath(request.path) {
            guard let api else { return Self.text(404, "no operation logic") }
            var answer = await api(request)
            for name in ["set-cookie", "content-security-policy"] { answer.headers[name] = nil }
            if answer.headers["cache-control"] == nil { answer.headers["cache-control"] = "no-store" }
            if answer.headers["content-type"] == nil { answer.headers["content-type"] = "application/octet-stream" }
            return answer
        }
        guard let file = resolve(request.path), let data = try? Data(contentsOf: file) else { return Self.text(404, "not found") }
        let type = Self.types[file.pathExtension.lowercased()] ?? "application/octet-stream"
        var headers = ["content-type": type.hasPrefix("text/") ? type + "; charset=utf-8" : type, "cache-control": "no-store"]
        if type == "text/html" { headers["content-security-policy"] = Self.contentSecurityPolicy }
        return PluginHTTPResponse(status: 200, headers: headers, body: data)
    }

    private static func text(_ status: Int, _ text: String) -> PluginHTTPResponse {
        PluginHTTPResponse(status: status, headers: ["content-type": "text/plain; charset=utf-8", "cache-control": "no-store"], body: Data(text.utf8))
    }

    /// What pages are made of. The same on every platform, whatever its own list says.
    private static let types: [String: String] = [
        "html": "text/html", "htm": "text/html", "js": "text/javascript", "mjs": "text/javascript", "css": "text/css", "json": "application/json",
        "map": "application/json", "txt": "text/plain", "md": "text/markdown", "xml": "text/xml", "wasm": "application/wasm", "pdf": "application/pdf",
        "svg": "image/svg+xml", "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp", "avif": "image/avif",
        "ico": "image/x-icon", "bmp": "image/bmp", "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf",
        "mp4": "video/mp4", "m4v": "video/mp4", "webm": "video/webm", "mov": "video/quicktime", "mp3": "audio/mpeg", "m4a": "audio/mp4", "wav": "audio/wav", "ogg": "audio/ogg",
    ]

    /// Maps a URL path to a file inside the plugin folder; nil if it would escape it.
    private func resolve(_ path: String) -> URL? {
        let path = path.isEmpty || path == "/" ? "/index.html" : path
        let file = root.appendingPathComponent(String(path.dropFirst())).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/") else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        return file
    }
}
