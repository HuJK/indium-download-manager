import Foundation

/// One entry of a plug-in's log, or of the app's own.
public struct LogLine: Codable, Hashable, Sendable {
    /// Who says so. A plug-in cannot write for the app.
    public enum Writer: String, Codable, Sendable { case plugin, app }

    public var time: Date
    public var by: Writer
    public var level: PluginLogLevel
    public var text: String

    public init(time: Date = Date(), by: Writer, level: PluginLogLevel, _ text: String) {
        self.time = time
        self.by = by
        self.level = level
        self.text = text
    }

    /// To be shared: the lines of a longer text are set in, so that none looks like an entry.
    public var shared: String {
        "\(Self.stamp.string(from: time)) [\(by.rawValue)] \(level.rawValue): " + text.replacingOccurrences(of: "\n", with: "\n    ")
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
}

/// The last entries, one JSON object a line, so that no text can look like another entry.
@MainActor
public final class LogFile {
    public static let limit = 300

    public private(set) var lines: [LogLine]
    private let file: URL
    /// Entries in the file, which is written anew when it has too many old ones.
    private var written: Int

    public init(_ file: URL) {
        self.file = file
        let read = (try? Data(contentsOf: file))?.split(separator: 0x0A) ?? []
        written = read.count
        lines = read.suffix(Self.limit).compactMap { try? Self.decoder.decode(LogLine.self, from: $0) }
    }

    public func add(_ line: LogLine) {
        lines.append(line)
        if lines.count > Self.limit { lines.removeFirst(lines.count - Self.limit) }
        guard let data = Self.encoded(line) else { return }
        if written < Self.limit * 2, let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            if (try? handle.seekToEnd()) != nil, (try? handle.write(contentsOf: data)) != nil { return written += 1 }
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? lines.compactMap(Self.encoded).reduce(Data(), +).write(to: file, options: .atomic)
        written = lines.count
    }

    public func clear() {
        lines = []
        written = 0
        try? FileManager.default.removeItem(at: file)
    }

    private static func encoded(_ line: LogLine) -> Data? { (try? encoder.encode(line)).map { $0 + [0x0A] } }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }()
}
