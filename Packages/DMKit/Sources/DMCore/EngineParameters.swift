import Foundation

// What an engine is given when a task is made (user decision 2026-12-23): every parameter of a create-task
// request is shown to the user in the new-task window. What can be written down can be changed there; a
// handle can only be looked at (`TaskHandle.stringify`).

/// One parameter of an engine.
public struct EngineParameter: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        /// Text, which `TaskRequest.text(of:)` reads and `set` writes.
        case text
        /// Text too, which is one of these; the empty one is what goes without saying.
        case choice([Option])
        /// Something of the app's: only an interface can fill it in.
        case handle(TaskHandleKind)
    }

    public struct Option: Hashable, Sendable {
        public var value: String
        public var title: String
        public init(_ value: String, _ title: String) { (self.value, self.title) = (value, title) }
    }

    public var name: String
    public var title: String
    public var kind: Kind
    public var required: Bool
    public var id: String { name }
    /// The user can write or choose it, unlike a handle.
    public var isWritten: Bool { if case .handle = kind { false } else { true } }

    public init(_ name: String, _ title: String, kind: Kind = .text, required: Bool = false) {
        self.name = name
        self.title = title
        self.kind = kind
        self.required = required
    }

    public static let url = EngineParameter("url", L("Address"), required: true)
    public static let method = EngineParameter("method", L("Method"))
    public static let headers = EngineParameter("headers", L("Headers"))
    public static let cookie = EngineParameter("cookie", "Cookie")
    public static let body = EngineParameter("body", L("Body"))
    public static let proxy = EngineParameter("proxy", L("Proxy"))
    public static let fingerprint = EngineParameter("fingerprint", L("Pose as Browser"), kind: .choice([
        Option("", L("Don't pose")), Option("chrome", "Chrome"), Option("safari", "Safari"), Option("firefox", "Firefox"), Option("edge", "Edge")]))
    public static let skipVerify = EngineParameter("skipVerify", L("Certificate"), kind: .choice([Option("", L("Check")), Option("true", L("Don't check"))]))
}

/// One way to fill an engine in. An engine may have several, and a request uses one of them: `builtin/http`
/// takes an address with its headers and cookies, or a download that is under way, never both.
public struct EngineForm: Hashable, Sendable {
    public var parameters: [EngineParameter]
    /// Several addresses can be one task (`url[]`); else each is a task of its own.
    public var takesSeveral: Bool
    /// The endings of the files it takes (a `file` handle).
    public var extensions: [String] = []

    public init(_ parameters: [EngineParameter], several: Bool = false) {
        self.parameters = parameters
        takesSeveral = several
    }

    /// The same, for more than one address.
    public var several: EngineForm { EngineForm(parameters, several: true) }

    /// The handle this way needs; nil: it can be filled in by hand.
    public var handle: TaskHandleKind? {
        parameters.lazy.compactMap { if case .handle(let kind) = $0.kind, $0.required { kind } else { nil } }.first
    }

    public static let request = EngineForm([.url, .method, .headers, .cookie, .body])
    /// With what `ConnectionOptions` has besides.
    public static let connection = EngineForm(request.parameters + [.proxy, .fingerprint, .skipVerify])
    public static let get = EngineForm([.url, .headers, .cookie])
    public static let link = EngineForm([.url])
    public static let webview = EngineForm.handle(.webview, "webview", L("Page"))
    /// A file the user picked, by its ending.
    public static func file(_ extensions: [String]) -> EngineForm {
        var form = handle(.file, "file", L("File"))
        form.extensions = extensions.map { $0.lowercased() }
        return form
    }
    public static func handle(_ kind: TaskHandleKind, _ name: String, _ title: String) -> EngineForm {
        EngineForm([EngineParameter(name, title, kind: .handle(kind), required: true)])
    }
}

/// What an engine area names in `parameters`: `"url"`, `"url[]"`, `"headers"`..., or `{ "file": ["ending", ...] }`.
public enum PluginParameter: Codable, Hashable, Sendable {
    case name(String)
    /// A file with one of these endings, instead of an address.
    case file([String])

    /// More than one address in a task.
    public static let addresses = "url[]"
    /// A page of the plugin's browser, instead of an address.
    public static let webview = "webview"

    private enum Keys: String, CodingKey { case file }

    public init(from decoder: Decoder) throws {
        if let name = try? decoder.singleValueContainer().decode(String.self) {
            guard [Self.addresses, Self.webview, PluginManifest.firewallParameter].contains(name) || EngineForm.connection.parameters.contains(where: { $0.name == name }) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown parameter \"\(name)\""))
            }
            self = .name(name)
            return
        }
        let endings = try decoder.container(keyedBy: Keys.self).decode([String].self, forKey: .file)
        guard !endings.isEmpty, endings.allSatisfy({ !$0.isEmpty && !$0.contains(".") && !$0.contains("/") }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "file needs the endings it takes, without the dot"))
        }
        self = .file(endings)
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .name(let name):
            var c = encoder.singleValueContainer()
            try c.encode(name)
        case .file(let endings):
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(endings, forKey: .file)
        }
    }
}

extension PluginArea {
    /// The ways to fill the area's engine in: by what it names of a request, with a file, and with a page. One that names
    /// no address cannot be filled in by hand.
    public var forms: [EngineForm] {
        guard let parameters else { return [.request] }
        var written: Set<String> = [], others: [EngineForm] = []
        for parameter in parameters {
            switch parameter {
            case .name(PluginManifest.firewallParameter): break
            case .name(PluginParameter.webview): others.append(.webview)
            case .name(let name): written.insert(name)
            case .file(let endings): others.append(.file(endings))
            }
        }
        guard others.isEmpty || !written.isEmpty else { return others }
        return [EngineForm(EngineForm.connection.parameters.filter { $0.required || written.contains($0.name) }, several: written.contains(PluginParameter.addresses))] + others
    }

    /// What the area's engine is given of a request.
    public var form: EngineForm { forms[0] }
}

extension TaskRequest {
    /// The address that stands for something only the app has, by the code a program knows it by.
    public static let refScheme = "indium-ref"
    public var ref: String? {
        guard url.scheme == Self.refScheme else { return nil }
        return String(url.absoluteString.dropFirst(Self.refScheme.count + 1)).removingPercentEncoding
    }

    /// The address that stands for the file the user picked: the task has it (`PickedFile`).
    public static let fileScheme = "indium-file"
    public var pickedFile: String? {
        guard url.scheme == Self.fileScheme else { return nil }
        return String(url.absoluteString.dropFirst(Self.fileScheme.count + 1)).removingPercentEncoding
    }
    public static func picked(_ name: String) -> TaskRequest {
        TaskRequest(url: URL(string: fileScheme + ":" + (name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file"))!)
    }

    /// Only what the engine takes: nothing goes to it that the window does not show. Its connection options stay:
    /// an engine that has no parameter for them does not take the request at all (`EngineDeclaration.match`).
    public func limited(to form: EngineForm) -> TaskRequest {
        let takes = Set(form.parameters)
        var request = self
        if !takes.contains(.method) { request.method = "GET" }
        if !takes.contains(.body) { request.body = nil }
        if !takes.contains(.cookie) { request.cookies = nil }
        request.headers = headers.filter { takes.contains(Self.isCookie($0.key) ? .cookie : .headers) }
        return request
    }

    private static func isCookie(_ name: String) -> Bool { name.lowercased() == "cookie" }

    /// A parameter's value as text, as the window shows it; empty when the request has none.
    public func text(of parameter: EngineParameter) -> String {
        switch parameter {
        case .url: LinkText.text(of: url)
        case .method: method
        case .headers: headers.filter { !Self.isCookie($0.key) }.sorted { $0.key.lowercased() < $1.key.lowercased() }
            .map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        case .cookie: headers.first { Self.isCookie($0.key) }?.value ?? ""
        case .body: body ?? ""
        case .proxy: connection.proxy ?? ""
        case .fingerprint: connection.fingerprint ?? ""
        case .skipVerify: connection.skipVerify ? "true" : ""
        default: ""
        }
    }

    /// Whether there is something in it worth showing: the address, and whatever is not the usual.
    public func fills(_ parameter: EngineParameter) -> Bool {
        parameter == .method ? method.uppercased() != "GET" : !text(of: parameter).isEmpty
    }

    /// Takes over what the user wrote; false, and nothing changes, when it cannot be read.
    @discardableResult
    public mutating func set(_ parameter: EngineParameter, to text: String) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch parameter {
        case .url:
            guard let url = LinkText.url(line), let scheme = url.scheme, !scheme.isEmpty,
                  url.host != nil || !["http", "https"].contains(scheme.lowercased()) else { return false }
            // An address of its own now: it does not come from the old one.
            if url != self.url { rawURL = nil }
            self.url = url
        case .method:
            guard line.allSatisfy({ $0.isASCII && $0.isLetter }) else { return false }
            method = line.isEmpty ? "GET" : line.uppercased()
        case .headers:
            var read: [String: String] = [:]
            for raw in text.split(whereSeparator: \.isNewline) where !raw.allSatisfy(\.isWhitespace) {
                guard let colon = raw.firstIndex(of: ":") else { return false }
                let name = raw[..<colon].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !name.contains(" "), !Self.isCookie(name) else { return false }
                read[name] = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            headers = headers.filter { Self.isCookie($0.key) }.merging(read) { $1 }
        case .cookie:
            headers = headers.filter { !Self.isCookie($0.key) }
            if !line.isEmpty { headers["Cookie"] = line }
        case .body:
            body = text.isEmpty ? nil : text
        case .proxy:
            guard !line.isEmpty else { connection.proxy = nil; break }
            guard let proxy = ConnectionOptions.proxy(line) else { return false }
            connection.proxy = proxy
        case .fingerprint:
            connection.fingerprint = line.isEmpty ? nil : line
        case .skipVerify:
            connection.skipVerify = line == "true"
        default:
            return false
        }
        return true
    }
}
