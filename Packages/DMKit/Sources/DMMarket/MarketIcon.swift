import DMCore
import Foundation

/// A plugin's picture for those who have not installed it: a file next to the list, named by its own hash, so the list's
/// signature covers it too. The plugin has the same file in its bundle.
public enum MarketIcon {
    public static let maxSize: Int64 = 256 << 10

    /// What an index may name: "icons/<sha256>.<type>", next to the index.
    public static func isValid(_ name: String) -> Bool {
        name.range(of: #"^icons/[0-9a-f]{64}\.(png|jpg|gif|webp|ico)$"#, options: .regularExpression) != nil
    }

    /// Nil: not a picture that both the app and a web page can show, or too big for a small one.
    static func name(for data: Data) -> String? {
        guard data.count <= maxSize, let type = type(of: data) else { return nil }
        return "icons/\(Digest.sha256Hex(data)).\(type)"
    }

    private static func type(of data: Data) -> String? {
        let start = [UInt8](data.prefix(12))
        func has(_ bytes: [UInt8], at offset: Int = 0) -> Bool { start.dropFirst(offset).starts(with: bytes) }
        if has([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
        if has([0xFF, 0xD8, 0xFF]) { return "jpg" }
        if has(Array("GIF8".utf8)) { return "gif" }
        if has(Array("RIFF".utf8)), has(Array("WEBP".utf8), at: 8) { return "webp" }
        if has([0, 0, 1, 0]) { return "ico" }
        return nil
    }

    /// Where the entry's picture is; nil: it has none.
    static func url(of entry: MarketEntry, list: URL) -> URL? {
        entry.icon.flatMap { isValid($0) ? URL(string: $0, relativeTo: list)?.absoluteURL : nil }
    }

    /// The file is the one the signed list names.
    static func matches(_ data: Data, _ name: String) -> Bool { name.hasPrefix("icons/\(Digest.sha256Hex(data)).") }
}
