import DMCore
import Foundation

/// `manifest.json` of a Gopeed extension (`gopeed@2`).
public struct GopeedManifest: Codable, Hashable, Sendable {
    public struct Repository: Codable, Hashable, Sendable {
        public var url: String?
        public var directory: String?

        public init(url: String? = nil, directory: String? = nil) {
            self.url = url
            self.directory = directory
        }
    }

    public struct Match: Codable, Hashable, Sendable {
        /// Chrome-style match patterns (see `MatchPattern`).
        public var urls: [String]?
        /// The script also runs when the request carries one of these label keys.
        public var labels: [String]?

        public init(urls: [String]? = nil, labels: [String]? = nil) {
            self.urls = urls
            self.labels = labels
        }
    }

    public struct Script: Codable, Hashable, Sendable {
        /// "onResolve", "onStart", "onError" or "onDone".
        public var event: String
        public var match: Match?
        /// JS file, relative to the extension folder.
        public var entry: String

        public init(event: String, match: Match? = nil, entry: String) {
            self.event = event
            self.match = match
            self.entry = entry
        }
    }

    public struct Option: Codable, Hashable, Sendable {
        public var label: String
        public var value: JSHostValue

        public init(label: String, value: JSHostValue) {
            self.label = label
            self.value = value
        }
    }

    public struct Setting: Codable, Hashable, Sendable {
        public var name: String
        public var title: String?
        public var description: String?
        public var required: Bool?
        /// "string", "number" or "boolean".
        public var type: String?
        public var value: JSHostValue?
        public var options: [Option]?

        public init(name: String, title: String? = nil, description: String? = nil, required: Bool? = nil,
                    type: String? = nil, value: JSHostValue? = nil, options: [Option]? = nil) {
            self.name = name
            self.title = title
            self.description = description
            self.required = required
            self.type = type
            self.value = value
            self.options = options
        }
    }

    public var name: String
    public var author: String?
    public var title: String?
    public var description: String?
    public var icon: String?
    public var version: String?
    public var homepage: String?
    public var repository: Repository?
    public var scripts: [Script]
    public var settings: [Setting]

    public init(name: String, author: String? = nil, title: String? = nil, description: String? = nil,
                icon: String? = nil, version: String? = nil, homepage: String? = nil,
                repository: Repository? = nil, scripts: [Script] = [], settings: [Setting] = []) {
        self.name = name
        self.author = author
        self.title = title
        self.description = description
        self.icon = icon
        self.version = version
        self.homepage = homepage
        self.repository = repository
        self.scripts = scripts
        self.settings = settings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        author = try c.decodeIfPresent(String.self, forKey: .author)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        homepage = try c.decodeIfPresent(String.self, forKey: .homepage)
        repository = try c.decodeIfPresent(Repository.self, forKey: .repository)
        scripts = try c.decodeIfPresent([Script].self, forKey: .scripts) ?? []
        settings = try c.decodeIfPresent([Setting].self, forKey: .settings) ?? []
    }

    /// "author@name", or just the name when there is no author.
    public var identity: String {
        guard let author, !author.isEmpty else { return name }
        return "\(author)@\(name)"
    }

    /// Reads `manifest.json` from an extension folder.
    public static func load(from directory: URL) throws -> GopeedManifest {
        let data = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        return try JSONDecoder().decode(GopeedManifest.self, from: data)
    }
}

extension GopeedManifest {
    /// The extension as its converted plugin manifest describes it (plan section 14: after the
    /// conversion the app no longer reads `manifest.json`). Nil when the plugin is not a Gopeed extension.
    public init?(converted plugin: PluginManifest) {
        guard let gopeed = plugin.gopeed else { return nil }
        self.init(
            name: gopeed.name, author: gopeed.author, title: gopeed.title, description: plugin.summary,
            icon: plugin.icon, version: gopeed.version, homepage: plugin.homepage,
            scripts: gopeed.scripts.map {
                Script(event: $0.event,
                       match: Match(urls: $0.urls.isEmpty ? nil : $0.urls, labels: $0.labels.isEmpty ? nil : $0.labels),
                       entry: $0.entry)
            },
            settings: (plugin.settings ?? []).map { field in
                Setting(name: field.name, title: field.title, description: field.description, required: field.required,
                        type: field.kind == .secret ? "string" : field.type,
                        value: field.value.flatMap(JSHostValue.init(json:)),
                        options: field.options?.compactMap { option in
                            JSHostValue(json: option.value).map { Option(label: option.label, value: $0) }
                        })
            })
    }
}

extension JSHostValue {
    /// The same value from a `JSONValue`.
    public init?(json: JSONValue) {
        guard let data = try? JSONEncoder().encode(json),
              let value = try? JSONDecoder().decode(JSHostValue.self, from: data) else { return nil }
        self = value
    }
}
