import Foundation

/// What a task downloads: the only thing the operation side hands to the engine side (plan
/// section 3). The app keeps it and gives it to the engine, unchanged, every time the engine starts.
public struct TaskDescriptor: Codable, Hashable, Sendable {
    /// `self` (the plugin's own engine) or a built-in engine id. A stored descriptor always names a
    /// concrete engine; `auto` and `ask` exist only while a task is being proposed.
    public var engine: String
    /// What the user (or the page) gave: a link, a magnet, a line of text.
    public var input: String?
    /// Suggested name for the result.
    public var name: String?
    public var requests: [DescriptorRequest]
    /// `jar`: the engine gets the proposing plugin's cookies when it starts (never stored here).
    public var cookies: CookieMode?
    /// Values of the new-task sheet's fields (`taskOptions`).
    public var options: [String: JSONValue]
    /// The plugin's settings at the time the task was made.
    public var settings: [String: JSONValue]
    /// Only the plugin's own engine understands it.
    public var payload: JSONValue?
    /// What the task may reach, besides the app's and its plugin's own firewalls: each of these must allow it
    /// too. Its engine keeps to them (the app does for a runtime that works for this one task).
    public var firewall: [FirewallRules]?

    public init(engine: String, input: String? = nil, name: String? = nil, requests: [DescriptorRequest] = [],
                cookies: CookieMode? = nil, options: [String: JSONValue] = [:], settings: [String: JSONValue] = [:],
                payload: JSONValue? = nil, firewall: [FirewallRules]? = nil) {
        self.engine = engine
        self.firewall = firewall
        self.input = input
        self.name = name
        self.requests = requests
        self.cookies = cookies
        self.options = options
        self.settings = settings
        self.payload = payload
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        engine = try c.decode(String.self, forKey: .engine)
        input = try c.decodeIfPresent(String.self, forKey: .input)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        requests = try c.decodeIfPresent([DescriptorRequest].self, forKey: .requests) ?? []
        cookies = try c.decodeIfPresent(CookieMode.self, forKey: .cookies)
        options = try c.decodeIfPresent([String: JSONValue].self, forKey: .options) ?? [:]
        settings = try c.decodeIfPresent([String: JSONValue].self, forKey: .settings) ?? [:]
        payload = try c.decodeIfPresent(JSONValue.self, forKey: .payload)
        firewall = try c.decodeIfPresent([FirewallRules].self, forKey: .firewall)
    }

    /// The plain requests (no web-page request references).
    public var plainRequests: [TaskRequest] {
        requests.compactMap { if case .request(let r) = $0 { return r } else { return nil } }
    }

    public static let selfEngine = "self"
    public static let auto = "auto"
}

/// One request of a descriptor: a URL with headers, or a reference to a request the app saw in a
/// web page (`{ "ref": "..." }`, plan section 10), which the engine can only use for a delegated transfer.
public enum DescriptorRequest: Codable, Hashable, Sendable {
    case request(TaskRequest)
    case ref(String)

    private enum Keys: String, CodingKey { case ref }

    public init(from decoder: Decoder) throws {
        if let c = try? decoder.container(keyedBy: Keys.self), let ref = try c.decodeIfPresent(String.self, forKey: .ref) {
            self = .ref(ref)
        } else {
            self = .request(try TaskRequest(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .request(let r): try r.encode(to: encoder)
        case .ref(let ref):
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(ref, forKey: .ref)
        }
    }
}

public enum CookieMode: String, Codable, Hashable, Sendable {
    /// The proposing plugin's cookie jar, read when the engine starts.
    case jar
}

extension DownloadTask {
    /// The task's descriptor. Tasks saved before descriptors existed get one made from their files.
    public var effectiveDescriptor: TaskDescriptor {
        if let descriptor { return descriptor }
        return TaskDescriptor(engine: engine.id, input: source.originURL?.absoluteString,
                              name: kind == .folder ? folderName : entries.first?.name,
                              requests: entries.map { .request($0.request) })
    }
}
