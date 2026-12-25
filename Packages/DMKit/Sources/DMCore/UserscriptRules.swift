import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a userscript may ask the app for through its channel (plan section 14, userscript compatibility):
/// which grant each command needs, where `GM_xmlhttpRequest` may connect, and the limits on stored
/// values. The app's channel (`UserscriptChannel`) only carries messages; the rules are here.
public enum UserscriptRules {
    /// One stored value (JSON text).
    public static let maxValueBytes = 2 << 20
    /// All of a script's values: they are written into every page it runs on (`GM_getValue` is synchronous).
    public static let maxStoreBytes = 8 << 20
    /// A `GM_xmlhttpRequest` response.
    public static let maxResponseBytes = 64 << 20
    /// All of a script's `@resource` files: also written into every page.
    public static let maxResourceBytes = 4 << 20
    /// How long the app holds a `poll` before answering with nothing.
    public static let pollSeconds: TimeInterval = 25

    /// One tab's data (`GM_saveTab`), and how many tabs' data a script keeps.
    public static let maxTabDataBytes = 1 << 20
    public static let maxTabsWithData = 200
    /// One message between copies of a script (`window.postMessage(data, 'tampermonkey:*')`).
    public static let maxMessageBytes = 1 << 20

    public enum Command: String, CaseIterable, Sendable {
        case setValues, poll, xhr, abort, download, openTab, closeTab, menu, notify, clipboard
        case getTab, saveTab, getTabs, closeSelf, focusSelf, abortDownload, cookie, message, audio
    }

    /// Where a message between copies of a script goes: `tampermonkey:*` (every other copy that
    /// listens) or `tampermonkey:<id>` (the copy that sent an earlier one). `tampermonkey:self`
    /// stays in the page. Nil: not a message for the app.
    public enum MessageTarget: Equatable, Sendable {
        case all
        case copy(String)

        public init?(_ text: String) {
            guard text != "self", !text.isEmpty, text.count <= 64 else { return nil }
            self = text == "*" ? .all : .copy(text)
        }
    }

    /// The grant (and permission) a command needs. `poll` only waits for events.
    public static func isAllowed(_ command: Command, grants: [String], permissions: AreaPermissions) -> Bool {
        func has(_ set: Set<String>) -> Bool { grants.contains { set.contains($0) } }
        switch command {
        case .poll: return true
        case .setValues: return permissions.storage && has(UserscriptConversion.storageGrants)
        case .xhr, .abort: return has(UserscriptConversion.requestGrants)
        case .download, .abortDownload: return permissions.tasks && has(UserscriptConversion.downloadGrants)
        case .openTab, .closeTab: return has(UserscriptConversion.tabGrants)
        case .menu: return has(UserscriptConversion.menuGrants)
        case .notify: return has(UserscriptConversion.notificationGrants)
        case .clipboard: return has(UserscriptConversion.clipboardGrants)
        case .getTab, .saveTab, .getTabs: return has(UserscriptConversion.tabDataGrants)
        case .closeSelf: return grants.contains("window.close")
        case .focusSelf: return grants.contains("window.focus")
        case .cookie: return has(UserscriptConversion.cookieGrants)
        // Tampermonkey needs no grant: only copies of the same script hear them (the app checks the world).
        case .message: return true
        case .audio: return has(UserscriptConversion.audioGrants)
        }
    }

    /// `GM_xmlhttpRequest` may reach http(s) hosts in the network permission, and the page's own
    /// host (Tampermonkey's `@connect self`: the script can read that site anyway).
    public static func allowsConnection(to url: URL, network: [HostPattern], pageHost: String?) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if let pageHost, pageHost.lowercased() == host { return true }
        return network.contains { $0.matches(host: host) }
    }

    /// A stored value is JSON text (what `JSON.stringify` made), at most `maxValueBytes`.
    public static func isValidValue(_ text: String) -> Bool {
        text.utf8.count <= maxValueBytes
            && (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil
    }

    /// The values a page starts with: every valid one, by key, until `maxStoreBytes`.
    public static func snapshot(of store: KeyValueStore) -> [String: String] {
        var values: [String: String] = [:]
        var total = 0
        for key in store.keys() {
            guard let text = store.get(key), isValidValue(text) else { continue }
            total += key.utf8.count + text.utf8.count
            if total > maxStoreBytes { break }
            values[key] = text
        }
        return values
    }

    public struct ValueChange: Equatable, Sendable {
        public var key: String
        public var old: String?
        public var new: String?
    }

    public enum ValueError: Error, LocalizedError, Equatable {
        case invalid(String)
        case full
        public var errorDescription: String? {
            switch self {
            case .invalid(let key): return L("GM_setValue: \(key) isn't a value that can be stored")
            case .full: return L("GM_setValue: this script has stored more than \(maxStoreBytes >> 20) MB")
            }
        }
    }

    /// Sets (a value) or deletes (nil) keys. Nothing changes when one value is invalid or the total
    /// would be too big. Returns the keys whose value changed.
    @discardableResult
    public static func apply(_ changes: [String: String?], to store: KeyValueStore) throws -> [ValueChange] {
        for (key, value) in changes {
            if let value, !isValidValue(value) { throw ValueError.invalid(key) }
        }
        var total = 0
        for key in Set(store.keys()).union(changes.keys) {
            let value = changes.keys.contains(key) ? changes[key]! : store.get(key)
            if let value { total += key.utf8.count + value.utf8.count }
        }
        if total > maxStoreBytes { throw ValueError.full }
        var changed: [ValueChange] = []
        for key in changes.keys.sorted() {
            let old = store.get(key)
            let new = changes[key]!
            guard old != new else { continue }
            if let new { try store.set(key, new) } else { try store.remove(key) }
            changed.append(ValueChange(key: key, old: old, new: new))
        }
        return changed
    }

    /// `GM_openInTab`: http(s) only (the host browser's `web.navigate` still decides).
    public static func tabURL(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    /// A `@resource` file's type, from its URL.
    public static func mimeType(forResource url: String) -> String {
        let path = URL(string: url)?.path.lowercased() ?? url.lowercased()
        let types = ["css": "text/css", "js": "text/javascript", "json": "application/json", "html": "text/html",
                     "htm": "text/html", "txt": "text/plain", "xml": "application/xml", "svg": "image/svg+xml",
                     "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
                     "webp": "image/webp", "ico": "image/x-icon", "woff": "font/woff", "woff2": "font/woff2",
                     "ttf": "font/ttf", "otf": "font/otf"]
        let ext = path.split(separator: ".").last.map(String.init) ?? ""
        return types[ext] ?? "application/octet-stream"
    }
}

/// A `GM_xmlhttpRequest` as the page sends it (the channel's `xhr` command).
public struct UserscriptRequest: Decodable, Sendable {
    public struct Body: Decodable, Sendable {
        public var text: String?
        public var base64: String?
    }

    public var id: String
    public var method: String?
    public var url: String
    public var headers: [String: String]?
    public var body: Body?
    /// Milliseconds; 0 or nil: the default.
    public var timeout: Double?
    public var anonymous: Bool?
    public var user: String?
    public var password: String?
    /// `follow` (default), `error` or `manual`.
    public var redirect: String?
    /// More cookies to send (Tampermonkey's `cookie`).
    public var cookie: String?
    public var nocache: Bool?
    /// Ask the server whether a cached copy is still good (Tampermonkey's `revalidate`).
    public var revalidate: Bool?
    /// The page's `navigator.userAgent`.
    public var userAgent: String?
    /// Send the response's head and progress as events while it comes (`onprogress`,
    /// `onreadystatechange`), and with `stream` its body too, in pieces (`responseType: "stream"`).
    public var events: Bool?
    public var stream: Bool?

    /// Headers the app sets itself.
    static let ignoredHeaders: Set<String> = ["host", "content-length", "connection", "transfer-encoding"]

    /// The request to send. `cookies` are the host browser's cookies for the URL (nil when `anonymous`).
    public func urlRequest(cookieHeader: String?) -> URLRequest? {
        guard let url = URL(string: url) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = (method?.isEmpty == false ? method! : "GET").uppercased()
        if let timeout, timeout > 0 { request.timeoutInterval = timeout / 1000 }
        request.httpShouldHandleCookies = false
        var names = Set<String>()
        for (name, value) in headers ?? [:] where !Self.ignoredHeaders.contains(name.lowercased()) {
            request.setValue(value, forHTTPHeaderField: name)
            names.insert(name.lowercased())
        }
        if !names.contains("cookie"), anonymous != true, let joined = Self.mergeCookies(cookieHeader, cookie) {
            request.setValue(joined, forHTTPHeaderField: "Cookie")
        }
        if !names.contains("user-agent"), let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        if !names.contains("authorization"), let user, !user.isEmpty {
            let token = Data("\(user):\(password ?? "")".utf8).base64EncodedString()
            request.setValue("Basic " + token, forHTTPHeaderField: "Authorization")
        }
        if nocache == true {
            request.cachePolicy = .reloadIgnoringLocalCacheData
            if !names.contains("cache-control") { request.setValue("no-cache", forHTTPHeaderField: "Cache-Control") }
        } else if revalidate == true {
            request.cachePolicy = .reloadRevalidatingCacheData
            if !names.contains("cache-control") { request.setValue("max-age=0", forHTTPHeaderField: "Cache-Control") }
        }
        if let text = body?.text {
            request.httpBody = Data(text.utf8)
        } else if let base64 = body?.base64 {
            request.httpBody = Data(base64Encoded: base64)
        }
        return request
    }

    /// Response headers the way XMLHttpRequest's `getAllResponseHeaders()` lists them. `Set-Cookie`
    /// is left out, as browsers do: the app stores the cookies in the host browser, and a script never
    /// sees their values (also HttpOnly ones), whatever the host's cookie mode.
    public static func headerText(_ response: HTTPURLResponse) -> String {
        response.allHeaderFields.compactMap { key, value -> String? in
            guard let name = (key as? String)?.lowercased(), !hiddenResponseHeaders.contains(name) else { return nil }
            return "\(name): \(value)"
        }.sorted().joined(separator: "\r\n")
    }

    static let hiddenResponseHeaders: Set<String> = ["set-cookie", "set-cookie2"]

    /// The cookies to send: the browser's, with the script's `cookie` added; a cookie the script
    /// names replaces the browser's of the same name (Tampermonkey patches the set, it does not repeat).
    public static func mergeCookies(_ browser: String?, _ script: String?) -> String? {
        func pairs(_ text: String?) -> [(name: String, text: String)] {
            (text ?? "").split(separator: ";").compactMap { part in
                let item = part.trimmingCharacters(in: .whitespaces)
                guard !item.isEmpty else { return nil }
                let name = item.split(separator: "=", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? item
                return (name, item)
            }
        }
        let added = pairs(script)
        let names = Set(added.map(\.name))
        let all = pairs(browser).filter { !names.contains($0.name) } + added
        return all.isEmpty ? nil : all.map(\.text).joined(separator: "; ")
    }
}

/// A `GM_download` (the channel's `download` command).
public struct UserscriptDownload: Decodable, Sendable {
    /// An http(s) URL; empty when the script gave a Blob or File (`data`).
    public var url: String
    public var name: String?
    public var headers: [String: String]?
    public var userAgent: String?
    /// The script's id for this download: progress and the end come back as events with it.
    public var id: String?
    /// `saveAs` (or `conflictAction: "prompt"`): the new-task window opens, filled in.
    public var saveAs: Bool?
    /// A Blob or File's bytes (base64) and type: saved at once as a finished task.
    public var data: String?
    public var mime: String?

    /// The largest Blob a script can save this way (it goes through the page's channel).
    public static let maxDataBytes = 64 << 20
}

extension UserscriptRules {
    /// XMLHttpRequest's `statusText` (HTTP/2 has no reason phrase, and Foundation's is localized).
    public static func statusText(_ code: Int) -> String {
        let texts = [200: "OK", 201: "Created", 202: "Accepted", 204: "No Content", 206: "Partial Content",
                     301: "Moved Permanently", 302: "Found", 303: "See Other", 304: "Not Modified",
                     307: "Temporary Redirect", 308: "Permanent Redirect", 400: "Bad Request", 401: "Unauthorized",
                     403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 409: "Conflict", 410: "Gone",
                     413: "Payload Too Large", 415: "Unsupported Media Type", 429: "Too Many Requests",
                     500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway",
                     503: "Service Unavailable", 504: "Gateway Timeout"]
        return texts[code] ?? ""
    }
}
