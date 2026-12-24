import Foundation

/// What is known of a response in a web page before its body: what tells a file from a page (plan section 10). Which
/// ones are downloads is for the plugin whose page it is to say (`download` event), by its own settings.
public struct PageResponse: Equatable, Sendable {
    public var url: URL?
    public var status: Int
    /// The media type alone, lowercased; nil: the server gave none.
    public var type: String?
    /// The name in `Content-Disposition`.
    public var name: String?
    /// `Content-Length`: of what is sent, which a content coding makes smaller than the file.
    public var length: Int64?
    /// Marked as an attachment (`Content-Disposition: attachment`).
    public var isAttachment: Bool
    /// Whether the browser can show the type. Without a type there is nothing to go by: it can.
    public var canShow: Bool

    /// From response fields with lowercased names. `canShow`: WebKit's own answer, where there is one.
    public init(url: URL?, status: Int = 200, headers: [String: String], name: String? = nil, canShow: Bool? = nil) {
        self.url = url
        self.status = status
        self.name = name
        type = Self.mediaType(headers["content-type"])
        length = headers["content-length"].flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
        isAttachment = (headers["content-disposition"] ?? "").trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment")
        self.canShow = canShow ?? type.map(Self.displayable) ?? true
    }

    /// What every browser takes for a file. For plugins that leave it to the app (`downloads: "on"`), or gave no answer.
    public var isFile: Bool { isAttachment || !canShow }

    /// `text/html; charset=utf-8` -> `text/html`; nil when empty.
    static func mediaType(_ value: String?) -> String? {
        guard let type = value?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(),
              !type.isEmpty else { return nil }
        return type
    }

    /// Types a browser shows, compared loosely: the same `.bin` is `application/macbinary` on the
    /// iOS simulator and `application/octet-stream` on a Mac, and neither is shown.
    static func displayable(_ type: String) -> Bool {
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
}
