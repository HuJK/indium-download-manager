import Foundation

/// How the browser decides that a response is a file to download rather than a page to show
/// (plan section 10, 代理的兩條路). One setting for both of the proxy's routes and for WebKit's own
/// answer when the proxy did not decide; each rule can be turned off.
public struct DownloadGuess: Codable, Equatable, Sendable {
    /// Marked as an attachment (`Content-Disposition: attachment`).
    public var attachment: Bool
    /// Of a type the browser cannot show.
    public var undisplayable: Bool
    /// Larger than this many bytes (`Content-Length`); nil: size does not count.
    public var sizeOver: Int64?
    /// File name extensions that are always downloads, lowercased and without the dot.
    public var extensions: [String]

    public init(attachment: Bool = true, undisplayable: Bool = true, sizeOver: Int64? = nil, extensions: [String] = []) {
        self.attachment = attachment
        self.undisplayable = undisplayable
        self.sizeOver = sizeOver
        self.extensions = extensions
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        attachment = try container.decodeIfPresent(Bool.self, forKey: .attachment) ?? true
        undisplayable = try container.decodeIfPresent(Bool.self, forKey: .undisplayable) ?? true
        sizeOver = try container.decodeIfPresent(Int64.self, forKey: .sizeOver)
        extensions = try container.decodeIfPresent([String].self, forKey: .extensions) ?? []
    }

    /// What is known of a response when it is judged: its head, and the file name it suggests.
    public struct Response: Sendable {
        public var url: URL?
        /// The name from `Content-Disposition`, or nil.
        public var name: String?
        public var disposition: String?
        public var type: String?
        public var length: Int64?
        /// Whether the browser can show the type; nil: judged by the type alone (`displayable`).
        public var canShow: Bool?

        public init(url: URL?, name: String? = nil, disposition: String? = nil, type: String? = nil,
                    length: Int64? = nil, canShow: Bool? = nil) {
            self.url = url
            self.name = name
            self.disposition = disposition
            self.type = type
            self.length = length
            self.canShow = canShow
        }

        /// From response fields with lowercased names.
        public init(url: URL?, headers: [String: String], name: String? = nil, canShow: Bool? = nil) {
            self.init(url: url, name: name, disposition: headers["content-disposition"], type: headers["content-type"],
                      length: headers["content-length"].flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) },
                      canShow: canShow)
        }
    }

    public func isDownload(_ response: Response) -> Bool {
        if attachment, (response.disposition ?? "").trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment") {
            return true
        }
        if undisplayable {
            if let canShow = response.canShow {
                if !canShow { return true }
            } else if let type = Self.mediaType(response.type), !Self.displayable(type) {
                return true
            }
        }
        if let sizeOver, let length = response.length, length > sizeOver { return true }
        if !extensions.isEmpty {
            let names = [response.name, response.url?.lastPathComponent].compactMap { $0 }
            for name in names {
                let ext = (name as NSString).pathExtension.lowercased()
                if !ext.isEmpty, extensions.contains(ext) { return true }
            }
        }
        return false
    }

    /// `text/html; charset=utf-8` → `text/html`; nil when empty.
    static func mediaType(_ value: String?) -> String? {
        guard let type = value?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(),
              !type.isEmpty else { return nil }
        return type
    }

    /// Types a browser shows, compared loosely: the same `.bin` is `application/macbinary` on the
    /// iOS simulator and `application/octet-stream` on a Mac, and neither is shown.
    public static func displayable(_ type: String) -> Bool {
        let shown = ["text/", "image/", "video/", "audio/", "multipart/", "message/", "font/"]
        if shown.contains(where: { type.hasPrefix($0) }) { return true }
        return alsoShown.contains(type)
    }

    private static let alsoShown: Set<String> = [
        "application/xhtml+xml", "application/xml", "application/json", "application/javascript",
        "application/pdf", "application/vnd.apple.mpegurl", "application/x-mpegurl",
        "application/rss+xml", "application/atom+xml", "application/ld+json",
        "application/x-javascript", "application/ecmascript", "application/wasm",
        "application/dash+xml", "application/font-woff", "application/vnd.ms-fontobject",
    ]

    /// Extensions as the user typed them (`.zip, ISO  apk`): lowercased, without dots, no repeats.
    public static func extensions(from text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" || $0 == "，" || $0 == "、" })
            .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
