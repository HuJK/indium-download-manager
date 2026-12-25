import Foundation

// What a program asks the user in the middle of its work (design section 7, asking the user). The question is kept
// with its task, so that it is still there after the app was ended; the answer is not (it may be a password).

/// A file the user may tick.
public struct OfferedFile: Codable, Hashable, Sendable {
    public var name: String
    /// Folders above it, "" for none.
    public var path: String
    public var size: Int64?

    public init(name: String, path: String = "", size: Int64? = nil) {
        self.name = name
        self.path = path
        self.size = size
    }

    public init(_ file: ResolvedFile) {
        self.init(name: file.name.isEmpty ? FileNames.name(from: file.request.url) ?? file.request.url.host ?? "download" : file.name, path: file.path, size: file.size)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try c.decode(String.self, forKey: .name), path: try c.decodeIfPresent(String.self, forKey: .path) ?? "",
                  size: try c.decodeIfPresent(Double.self, forKey: .size).map { Int64($0) })
    }

    public var innerPath: String { path.isEmpty ? name : path + "/" + name }
}

/// One question of a plug-in's program.
public struct TaskPrompt: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Hashable, Sendable {
        /// Fields the app draws, like a plug-in's settings.
        case form
        /// Which of these files to download.
        case files
        /// A folder of the user's, wherever it is.
        case folder
        /// A website, which the program watches through a page object.
        case web
        /// A page of the plug-in's own.
        case page
        /// The program shows a page by itself once it may (a Gopeed extension's window).
        case open
    }

    /// The program's name for the question: asked again under the same one, it gets the answer it missed.
    public var id: String
    public var kind: Kind
    /// Whose program asks: a Gopeed task has several.
    public var plugin: String
    public var title: String
    public var message: String?
    public var fields: [PluginField]?
    /// The answer to `files`: the places in this list of what the user ticked.
    public var files: [OfferedFile]?
    /// For `folder`: the program is to change what is in it.
    public var writes: Bool?
    public var url: URL?
    /// An HTML file in the plug-in's folder, and what it is told.
    public var entry: String?
    public var params: JSONValue?

    public init(id: String, kind: Kind, plugin: String, title: String, message: String? = nil, fields: [PluginField]? = nil,
                url: URL? = nil, entry: String? = nil, params: JSONValue? = nil) {
        self.id = id
        self.kind = kind
        self.plugin = plugin
        self.title = title
        self.message = message
        self.fields = fields
        self.url = url
        self.entry = entry
        self.params = params
    }

    /// The question an engine that has its list only now asks (`start.choose`).
    public static func files(_ files: [OfferedFile], plugin: String) -> TaskPrompt {
        var prompt = TaskPrompt(id: "files", kind: .files, plugin: plugin, title: L("Choose Files to Download"))
        prompt.files = files
        return prompt
    }

    /// The one line a task shows while it waits.
    public var summary: String { message.map { title.isEmpty ? $0 : L("\(title): \($0)") } ?? title }

    /// A form's value for a field: what the user wrote, else what it began with.
    public func value(of field: PluginField, in written: [String: JSONValue]) -> JSONValue { written[field.name] ?? field.value ?? .null }

    /// The required fields nobody filled in.
    public func missing(in written: [String: JSONValue]) -> [PluginField] {
        (fields ?? []).filter { field in
            guard field.required == true, field.kind != .boolean else { return false }
            let value = value(of: field, in: written)
            return value == .null || value.stringValue?.isEmpty == true
        }
    }

    /// A form's answer: a value for every field.
    public func answer(_ written: [String: JSONValue]) -> JSONValue {
        .object(Dictionary((fields ?? []).map { ($0.name, value(of: $0, in: written)) }, uniquingKeysWith: { _, last in last }))
    }
}
