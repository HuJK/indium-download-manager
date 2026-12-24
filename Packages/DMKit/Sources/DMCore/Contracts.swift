import Foundation

// Types shared between the app, the JS runtime (DMRuntime) and the market (DMMarket).
// Keep this file small and stable: other modules are written against it.

/// One HTTP(-like) request that an engine can execute.
public struct TaskRequest: Codable, Hashable, Sendable {
    public var url: URL
    public var method: String
    public var headers: [String: String]
    public var body: String?
    /// Free-form labels. Gopeed extensions use them to route onStart/onError back to themselves.
    public var labels: [String: String]
    /// The address the user gave, when `url` is something derived from it (a CDN link, a blob: URL).
    /// Gopeed matches onStart/onError scripts against this one first.
    public var rawURL: URL?
    /// "jar": the app attaches the proposing plugin's login cookies each time the request is sent
    /// (plan section 9, `managed`), so the task record never holds them and a renewed login is used
    /// when the download goes on.
    public var cookies: String?
    /// A proxy, a browser's fingerprint, any certificate. Written as `proxy`, `fingerprint` and `skipVerify` beside the rest.
    public var connection: ConnectionOptions

    public init(url: URL, method: String = "GET", headers: [String: String] = [:],
                body: String? = nil, labels: [String: String] = [:], rawURL: URL? = nil, cookies: String? = nil,
                connection: ConnectionOptions = ConnectionOptions()) {
        self.connection = connection
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.labels = labels
        self.rawURL = rawURL
        self.cookies = cookies
    }

    public static let jar = "jar"
    public var usesCookieJar: Bool { cookies == Self.jar }

    /// True for `blob:` URLs, which only a plugin runtime can open (see the plugin stream engine).
    public var isBlob: Bool { url.scheme?.lowercased() == "blob" }

    /// Descriptors written by plugins may leave out everything but the URL.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(url: try c.decode(URL.self, forKey: .url),
                  method: try c.decodeIfPresent(String.self, forKey: .method) ?? "GET",
                  headers: try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:],
                  body: try c.decodeIfPresent(String.self, forKey: .body),
                  labels: try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:],
                  rawURL: try c.decodeIfPresent(URL.self, forKey: .rawURL),
                  cookies: try c.decodeIfPresent(String.self, forKey: .cookies),
                  connection: try ConnectionOptions(readingProxy: try c.decodeIfPresent(String.self, forKey: .proxy),
                                                    fingerprint: try c.decodeIfPresent(String.self, forKey: .fingerprint),
                                                    skipVerify: try c.decodeIfPresent(Bool.self, forKey: .skipVerify)))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(url, forKey: .url)
        try c.encode(method, forKey: .method)
        try c.encode(headers, forKey: .headers)
        try c.encodeIfPresent(body, forKey: .body)
        try c.encode(labels, forKey: .labels)
        try c.encodeIfPresent(rawURL, forKey: .rawURL)
        try c.encodeIfPresent(cookies, forKey: .cookies)
        try c.encodeIfPresent(connection.proxy, forKey: .proxy)
        try c.encodeIfPresent(connection.fingerprint, forKey: .fingerprint)
        if connection.skipVerify { try c.encode(true, forKey: .skipVerify) }
    }

    private enum CodingKeys: String, CodingKey { case url, method, headers, body, labels, rawURL, cookies, proxy, fingerprint, skipVerify }
}

/// One file produced by a resolver.
public struct ResolvedFile: Codable, Hashable, Sendable {
    /// File name (no directory part).
    public var name: String
    /// Directory inside the task folder, "" for the root. Uses "/" separators.
    public var path: String
    public var size: Int64?
    public var request: TaskRequest

    public init(name: String, path: String = "", size: Int64? = nil, request: TaskRequest) {
        self.name = name
        self.path = path
        self.size = size
        self.request = request
    }
}

/// What a resolver returns for a URL: one file, or a folder of files.
public struct ResolvedResource: Codable, Hashable, Sendable {
    /// Folder name when the resource is a folder; nil for a single file.
    public var name: String?
    public var files: [ResolvedFile]
    /// The plugin said that its engine makes one file of it (`tasks.create`, `folder: false`).
    public var oneFile: Bool?

    public init(name: String? = nil, files: [ResolvedFile]) {
        self.name = name
        self.files = files
    }
}

/// An error whose message should be shown to the user (Gopeed's `MessageError`).
public struct UserFacingError: Error, LocalizedError, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum PluginLogLevel: String, Codable, Sendable {
    case debug, info, warn, error
}

public typealias PluginLogger = @Sendable (PluginLogLevel, String) -> Void

/// Per-plugin string key-value storage (Gopeed's `gopeed.storage`, our `host.storage`).
public protocol KeyValueStore: AnyObject, Sendable {
    func get(_ key: String) -> String?
    func set(_ key: String, _ value: String)
    func remove(_ key: String)
    func keys() -> [String]
    func clear()
}

/// In-memory store, for tests and throwaway runs.
public final class MemoryKeyValueStore: KeyValueStore, @unchecked Sendable {
    private var values: [String: String]
    private let lock = NSLock()

    public init(_ values: [String: String] = [:]) { self.values = values }

    public func get(_ key: String) -> String? { lock.withLock { values[key] } }
    public func set(_ key: String, _ value: String) { lock.withLock { values[key] = value } }
    public func remove(_ key: String) { lock.withLock { _ = values.removeValue(forKey: key) } }
    public func keys() -> [String] { lock.withLock { values.keys.sorted() } }
    public func clear() { lock.withLock { values.removeAll() } }
}

/// File-backed store: one JSON object per plugin, written atomically on every change.
public final class JSONFileKeyValueStore: KeyValueStore, @unchecked Sendable {
    private let fileURL: URL
    private var values: [String: String]
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            values = decoded
        } else {
            values = [:]
        }
    }

    public func get(_ key: String) -> String? { lock.withLock { values[key] } }
    public func set(_ key: String, _ value: String) { mutate { $0[key] = value } }
    public func remove(_ key: String) { mutate { _ = $0.removeValue(forKey: key) } }
    public func keys() -> [String] { lock.withLock { values.keys.sorted() } }
    public func clear() { mutate { $0.removeAll() } }

    private func mutate(_ change: (inout [String: String]) -> Void) {
        lock.withLock {
            change(&values)
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(values) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }
}
