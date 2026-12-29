import Foundation

/// What `CrashRecorder` wrote as the app ended.
public struct CrashReport: Sendable, Equatable {
    public struct Frame: Sendable, Equatable {
        /// From the beginning of its file, which `build` tells from others of its name.
        public var offset: UInt64
        public var build: String
        public var image: String
    }

    /// The app's version and build, as given to `begin`.
    public var about: String
    public var date: Date
    /// How long the app had been running.
    public var after: TimeInterval
    public var signal: Int32
    public var code: Int
    public var address: String
    /// The work of the thread it ended on; nil: that is not known.
    public var label: RunLabel?
    /// All that was going on.
    public var running: [RunLabel]
    /// What the library said before it gave up.
    public var note: String?
    public var frames: [Frame]

    /// Nil: nothing was written, the app did not end that way.
    public init?(_ text: String) {
        var fields: [String: String] = [:]
        (running, frames) = ([], [])
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "running": if let label = RunLabel(text: parts[1]) { running.append(label) }
            case "frame":
                let words = parts[1].split(separator: " ", maxSplits: 2).map(String.init)
                guard words.count == 3, let offset = UInt64(words[0].dropFirst(2), radix: 16) else { continue }
                frames.append(Frame(offset: offset, build: words[1], image: words[2]))
            default: fields[parts[0]] = fields[parts[0]] ?? parts[1]
            }
        }
        guard let signal = fields["signal"].flatMap(Int32.init) else { return nil }
        self.signal = signal
        about = fields["about"] ?? ""
        date = Date(timeIntervalSince1970: fields["time"].flatMap(Double.init) ?? 0)
        after = fields["after"].flatMap(Double.init) ?? 0
        code = fields["code"].flatMap(Int.init) ?? 0
        address = fields["address"] ?? ""
        label = fields["label"].flatMap(RunLabel.init(text:))
        note = fields["note"]
    }

    // MARK: Whose it was

    public enum Cause: Hashable, Sendable {
        /// A plug-in's program, or what was done for it.
        case plugin(String)
        /// An engine of the app's own; the task, where that is known.
        case engine(String, task: UUID?)
        case unknown
    }

    /// Libraries that are files of their own, and make threads the app does not see begin: the engines', and the media core.
    public var engines = EngineDeclaration.builtins
    private static let devices: Set = ["indium_media.dll", "libindium_media.so"]
    private static let media = devices.union(["IndiumMedia", "indiumffmpeg.dll", "libindiumffmpeg.so"])
    /// The program itself and what its screens run in, on computers.
    private static let program: Set = ["Indium.exe", "indium_app.dll", "Indium", "indium", "jvm.dll", "libjvm.so"]

    /// On a computer a graphics card's driver works inside of the app, for the video devices: it may have been that. It was while they
    /// called it, or on a thread that nobody of the app's made.
    public var mayBeDriver: Bool {
        guard label == nil else { return false }
        if frames.contains(where: { Self.devices.contains($0.image) }) { return true }
        return !frames.contains { frame in Self.program.contains(frame.image) || Self.media.contains(frame.image) || engines.contains { $0.libraries.contains(frame.image) } }
    }

    public var cause: Cause {
        if let label { return Self.cause(label) }
        for frame in frames {
            if let engine = engines.first(where: { $0.libraries.contains(frame.image) }) { return .engine(engine.ref.id, task: nil) }
            // Its own threads work for one of those who use it; with several nobody knows for whom.
            if Self.media.contains(frame.image) {
                let users = Set(running.filter { ["ffmpeg", "linux.video"].contains($0.engine) }.map(Self.cause))
                return users.count == 1 ? users.first! : .unknown
            }
        }
        return .unknown
    }

    private static func cause(_ label: RunLabel) -> Cause {
        if let plugin = label.plugin, !plugin.hasPrefix("builtin/") { return .plugin(plugin) }
        return .engine(label.plugin ?? label.engine, task: label.task)
    }

    // MARK: For who repairs it

    public static func name(of signal: Int32) -> String {
        switch signal {
        case SIGSEGV: "SIGSEGV"
        case SIGILL: "SIGILL"
        case SIGABRT: "SIGABRT"
        case SIGFPE: "SIGFPE"
        #if !os(Windows)
        case SIGBUS: "SIGBUS"
        case SIGTRAP: "SIGTRAP"
        #endif
        default: "signal \(signal)"
        }
    }

    public var text: String {
        var lines = ["The app ended with \(Self.name(of: signal)) (code \(code), address \(address)) after \(Int(after)) s", about]
        if let note { lines.append(note) }
        if let label { lines.append("in " + Self.words(label)) }
        lines += running.filter { $0 != label }.map { "running: " + Self.words($0) }
        var builds: [String: String] = [:]
        for (i, frame) in frames.enumerated() {
            lines.append("\(i) \(frame.image) +0x\(String(frame.offset, radix: 16))")
            builds[frame.image] = frame.build
        }
        lines += builds.filter { $0.value != "-" }.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func words(_ label: RunLabel) -> String { [label.engine, label.plugin, label.task?.uuidString].compactMap { $0 }.joined(separator: " ") }
}
