import CCrash
import Foundation
#if canImport(Android)
import Android
#endif

/// Whose work a thread does. When native code ends the app, this is how the next launch knows whose it was.
public struct RunLabel: Hashable, Sendable, Codable {
    /// An engine's id, or what runs a plug-in: `js`, `wasm`, `linux` (`linux.video` with the video devices), `ffmpeg`.
    public var engine: String
    public var plugin: String?
    public var task: UUID?

    public init(_ engine: String, plugin: String? = nil, task: UUID? = nil) {
        self.engine = engine
        self.plugin = plugin
        self.task = task
    }

    /// For what asynchronous work has done on other threads (FFmpeg, the Linux environment).
    @TaskLocal public static var current: RunLabel?

    var text: String { [engine, plugin ?? "", task?.uuidString ?? ""].joined(separator: "\t") }

    init?(text: String) {
        let parts = text.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard let engine = parts.first, !engine.isEmpty else { return nil }
        self.init(engine, plugin: parts.dropFirst().first.flatMap { $0.isEmpty ? nil : $0 }, task: parts.dropFirst(2).first.flatMap(UUID.init(uuidString:)))
    }
}

/// Writes down what was going on when native code ends the app (CCrash).
public enum CrashRecorder {
    /// Once, before any engine: from now on a crash is written to `file`, which is emptied.
    public static func begin(file: URL, about: String) throws {
        let error = indium_crash_begin(file.path, "about " + about)
        guard error == 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
    }

    #if os(Windows)
    /// After another part of the program came that wants to know of crashes, too (Java).
    public static func again() { indium_crash_again() }
    /// For one that finds out by itself that something is wrong, and is about to end it all.
    public static let givesUp: @convention(c) () -> Void = { indium_crash_gives_up() }
    #endif

    /// Does the work under its label, on this thread.
    public static func run<T>(_ label: RunLabel?, _ work: () throws -> T) rethrows -> T {
        guard let label else { return try work() }
        var before = indium_crash_label()
        indium_crash_enter(label.text, &before)
        defer { indium_crash_leave(&before) }
        return try work()
    }

    /// This thread does nothing else as long as it lives.
    public static func mark(_ label: RunLabel) { indium_crash_enter(label.text, nil) }

    /// Threads that are somebody else's: the Linux environment's, by their container. `whose` says which it is on the thread that asks.
    public static func container(_ number: Int32, _ label: RunLabel?) { indium_crash_group(number, label?.text) }
    public static func ask(_ whose: @escaping @convention(c) () -> Int32) { indium_crash_ask(whose) }

    /// Why it is about to end.
    public static func note(_ text: String) { indium_crash_note(text) }

    /// All that is going on.
    public static var running: [RunLabel] {
        var text = [CChar](repeating: 0, count: 64 << 10)
        indium_crash_running(&text, text.count)
        return String(cString: text).split(separator: "\n").compactMap { RunLabel(text: String($0)) }
    }
}
