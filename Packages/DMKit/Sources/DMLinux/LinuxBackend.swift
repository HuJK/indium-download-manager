import CFirewall
import DMCore
import DMRuntime
import Foundation
#if canImport(CIndiumLinux)
import CIndiumLinux
#endif

/// A Linux backend call that failed: `code` is a Linux errno.
public struct LinuxError: Error, LocalizedError, Equatable {
    public var code: Int32
    public var message: String
    public init(_ code: Int32, _ message: String = "") {
        self.code = code
        self.message = message
    }
    public var errorDescription: String? {
        let names: [Int32: String] = [1: L("No permission"), 2: L("File not found"), 5: L("Input/output error"), 7: L("Argument list too long"),
                                      12: L("Out of memory"), 13: L("Access denied"), 17: L("Already exists"), 19: L("The Linux environment isn't running"),
                                      20: L("Not a folder"), 22: L("Invalid argument"), 27: L("File too large"), 36: L("Path too long")]
        let what = names[code] ?? L("Error \(code)")
        return message.isEmpty ? L("Linux environment: \(what)") : L("Linux environment: \(what) (\(message))")
    }
}

/// The Linux environment's backend (plan section 13): the ish-arm64 fork, one per process. Every
/// call runs on one serial queue, so a long import never blocks the main thread.
public final class LinuxBackend: @unchecked Sendable {
    public static let shared = LinuxBackend()

    /// Whether this platform has a backend.
    public static var isAvailable: Bool {
        #if canImport(CIndiumLinux)
        true
        #else
        false
        #endif
    }

    /// Programs run as code of this computer, not interpreted: for an app that may make code while it runs. Set before the
    /// first program; without the right to do so they are interpreted all the same. iOS lets no app do so.
    public static var translates: Bool {
        get { getenv("ISH_JIT").map { String(cString: $0) } == "1" }
        set { Self.tell(newValue) }
    }

    private static func tell(_ translates: Bool) {
        #if os(Windows)
        _ = _putenv_s("ISH_JIT", translates ? "1" : "0")
        #else
        setenv("ISH_JIT", translates ? "1" : "0", 1)
        #endif
    }

    private let queue = DispatchQueue(label: "indium.linux.backend", qos: .userInitiated)
    private let lock = NSLock()
    private var booted = false
    private var numbers: Set<Int32> = []
    private var policies: [Int32: NetworkPolicy] = [:]
    private var marks: [UInt32: Marked] = [:]
    private var exits: [Int32: @Sendable (Int32) -> Void] = [:]
    /// Roots being closed.
    private var closing: [String: Task<Void, Never>] = [:]

    private init() {}

    /// Runs a backend call on its queue.
    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let label = RunLabel.current
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try CrashRecorder.run(label, work) }) }
        }
    }

    private static func check(_ result: Int32, _ message: String = "") throws -> Int32 {
        if result < 0 { throw LinuxError(-result, message) }
        return result
    }

    /// Sockets the guests make go under `temporary`.
    func boot(temporary: URL) throws {
        #if canImport(CIndiumLinux)
        if lock.withLock({ booted }) { return }
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        Self.answerMounts()
        if getenv("ISH_JIT") == nil { Self.tell(false) }
        _ = try Self.check(ilx_boot(temporary.path, { _, container, _, status in
            LinuxBackend.shared.exited(container, status)
        }, nil))
        CrashRecorder.ask { ilx_current() }
        ilx_on_failure { CrashRecorder.note(String(cString: $0!)) }
        lock.withLock { booted = true }
        #else
        throw LinuxError(19, L("This platform has no Linux environment"))
        #endif
    }

    /// The containers' sockets ask the firewall: the app's rules, the container's plugin's (scope: its number)
    /// and, for a socket marked with one of its tasks (SO_MARK), that task's. What they ask on port 53 is
    /// answered here, where names are checked. Again whenever the app comes to the front: the system may
    /// have taken the name server's sockets back.
    func watchNetwork() {
        #if canImport(CIndiumLinux)
        ilx_set_firewall { container, mark, outbound, protocol_, peer, fd in
            // Its own loopback is nobody else's: only the app's rules look at that.
            guard container > 0 else { return indium_fw_check(0, outbound, protocol_, peer, fd) }
            guard indium_fw_check(container, outbound, protocol_, peer, fd) != 0 else { return 0 }
            guard mark != 0 else { return 1 }
            guard let scopes = LinuxBackend.shared.scopes(mark: mark, of: container) else { return 0 }
            return scopes.allSatisfy { indium_fw_check($0, outbound, protocol_, peer, fd) != 0 } ? 1 : 0
        }
        LinuxNameServer.shared.start()
        #endif
    }

    // MARK: Rules

    /// The rules of a container's plugin, and of its tasks by their mark. A task without rules of its own has
    /// a mark too (no scope: nothing more to ask), so a program may mark every socket.
    private struct Marked { var container: Int32; var scopes: [Int32]; var policy: NetworkPolicy? }

    /// Puts a plugin's rules in force for its container, now and whenever they change.
    func setPolicy(_ rules: FirewallRules, for container: Int32) {
        lock.withLock { policies[container] = NetworkPolicy(layers: [rules]) }
        rules.fill(scope: container)
    }

    /// A number for one of the container's tasks; its sockets marked with it are held to the task's rules.
    func mark(_ rules: [FirewallRules]?, for container: Int32) -> UInt32? {
        let layers = rules ?? []
        return lock.withLock {
            guard let mark = (1...UInt32(4096)).first(where: { marks[$0] == nil }) else { return nil }
            guard let scopes = FirewallScopes.shared.take(layers) else { return nil }
            marks[mark] = Marked(container: container, scopes: scopes, policy: layers.isEmpty ? nil : NetworkPolicy(layers: layers))
            return mark
        }
    }

    func forget(mark: UInt32) {
        FirewallScopes.shared.give(back: lock.withLock { marks.removeValue(forKey: mark)?.scopes ?? [] })
    }

    /// Nil: not a mark of this container's.
    fileprivate func scopes(mark: UInt32, of container: Int32) -> [Int32]? {
        lock.withLock { marks[mark].flatMap { $0.container == container ? $0.scopes : nil } }
    }

    /// What a name asked for by a container is held to, and the scopes that learn its addresses.
    func rules(of container: Int32, mark: UInt32) -> (policy: NetworkPolicy, scopes: [Int32]) {
        lock.withLock {
            var policy = policies[container] ?? .denyAll, scopes = [container]
            if let task = marks[mark], task.container == container, let more = task.policy {
                policy = policy.adding(more.layers)
                scopes += task.scopes
            }
            return (policy, scopes)
        }
    }

    // MARK: Containers

    /// A free container number, kept until `release`.
    func allocate() -> Int32? {
        lock.withLock {
            #if canImport(CIndiumLinux)
            let top = Int32(ILX_MAX_CONTAINERS)
            #else
            let top: Int32 = 63
            #endif
            guard let n = (1...top).first(where: { !numbers.contains($0) }) else { return nil }
            numbers.insert(n)
            return n
        }
    }

    func release(_ number: Int32) {
        setHandles(nil, for: number)
        CrashRecorder.container(number, nil)
        lock.withLock {
            numbers.remove(number)
            policies[number] = nil
            indium_fw_set(number, nil, 0, 1)
            for (mark, task) in marks where task.container == number {
                FirewallScopes.shared.give(back: task.scopes)
                marks[mark] = nil
            }
            exits[number] = nil
        }
    }

    /// Called on the reaper thread with wait(2)'s status when the container's first process ends.
    func onExit(_ number: Int32, _ handler: @escaping @Sendable (Int32) -> Void) {
        lock.withLock { exits[number] = handler }
    }

    private func exited(_ number: Int32, _ status: Int32) {
        let handler = lock.withLock { exits[number] }
        handler?(status)
    }

    /// Closes what is at `root` by `work`, after what is being closed there already. Whoever opens it waits for all of that:
    /// the mounts are the process's, whichever `LinuxEnvironment` asks.
    func close(_ root: String, _ work: @escaping @Sendable () async -> Void) {
        lock.withLock {
            let before = closing[root]
            closing[root] = Task.detached {
                await before?.value
                await work()
            }
        }
    }

    func waitUntilClosed(_ root: String) async { await lock.withLock { closing[root] }?.value }

    // MARK: Calls (on the queue)

    /// Makes a read-only layer out of an archive (tar or zip). Not on the queue: it needs no backend.
    static func makeLayer(_ archive: URL, at layer: URL) throws {
        #if canImport(CIndiumLinux)
        var message = [CChar](repeating: 0, count: 512)
        let result = ilx_make_image(archive.path, layer.path, &message, message.count)
        _ = try check(result, String(cString: message))
        #endif
    }

    /// Throws when a folder of `upper` would take the place of a link in `lower`, and hide all that is behind it.
    static func checkLayers(_ upper: URL, over lower: URL) throws {
        #if canImport(CIndiumLinux)
        var message = [CChar](repeating: 0, count: 512)
        let result = ilx_check_layers(upper.path, lower.path, &message, message.count)
        _ = try check(result, String(cString: message))
        #endif
    }

    /// A root at `root`: what is written goes to `store`, over `layers`, uppermost first.
    func openRoot(_ root: String, store: URL, layers: [URL]) throws {
        #if canImport(CIndiumLinux)
        let paths = layers.map { strdup($0.path) }
        defer { paths.forEach { free($0) } }
        let result = (paths.map { UnsafePointer($0) } + [nil]).withUnsafeBufferPointer { ilx_root_open(root, store.path, $0.baseAddress) }
        _ = try Self.check(result)
        #endif
    }

    /// Saves it and unmounts everything in it. Throws while a process has something open there.
    func closeRoot(_ root: String) throws {
        #if canImport(CIndiumLinux)
        _ = try Self.check(ilx_root_close(root))
        #endif
    }

    func openVolume(_ path: String, in root: String, store: URL) throws {
        #if canImport(CIndiumLinux)
        _ = try Self.check(ilx_volume_open(root, path, store.path), path)
        #endif
    }

    /// Copies what is at `path` now into a new store.
    func fillVolume(_ path: String, in root: String, store: URL) throws {
        #if canImport(CIndiumLinux)
        _ = try Self.check(ilx_volume_fill(root, path, store.path), path)
        #endif
    }

    /// The files a store that is not in use holds, `limit` at most. - isRoot: it is a root's, not a volume's
    static func files(in store: URL, isRoot: Bool, limit: Int) -> [String] {
        final class Found { var paths: [String] = []; let limit: Int; init(_ limit: Int) { self.limit = limit } }
        let found = Found(limit)
        #if canImport(CIndiumLinux)
        _ = ilx_store_list(store.path, isRoot, { context, path in
            let found = Unmanaged<Found>.fromOpaque(context!).takeUnretainedValue()
            found.paths.append(String(cString: path!))
            return found.paths.count < found.limit
        }, Unmanaged.passUnretained(found).toOpaque())
        #endif
        return found.paths
    }

    /// Writes what is only in memory.
    func save() {
        #if canImport(CIndiumLinux)
        ilx_sync()
        #endif
    }

    /// Shows a folder of the app's at `path`, with the names its disk takes. Links cannot be made there: the app follows paths
    /// in it too (`EngineFolder`).
    func mount(_ host: URL, in root: String, at path: String) throws {
        #if canImport(CIndiumLinux)
        EngineFolder.removeLinks(in: host)
        _ = try Self.check(Self.withAbilities(of: host) { ilx_mount(root, path, host.path, &$0) }, path)
        #endif
    }

    #if canImport(CIndiumLinux)
    /// What a folder's disk can do, as the bridge has it.
    private static func withAbilities<T>(of folder: URL, readOnly: Bool = false, _ work: (inout ilx_folder) -> T) -> T {
        let can = FolderAbilities(of: folder)
        return can.type.withCString { type in
            can.forbidden.withCString { forbidden in
                var folder = ilx_folder()
                folder.type = type
                folder.case_sensitive = can.caseSensitive ? 1 : 0
                folder.normalized = can.normalized ? 1 : 0
                folder.forbidden = forbidden
                folder.reserved = can.reserved ? 1 : 0
                folder.max_name = Int32(can.maxName)
                folder.max_file = UInt64(can.maxFile ?? 0)
                folder.sparse = can.sparse ? 1 : 0
                folder.permissions = can.permissions ? 1 : 0
                folder.read_only = readOnly ? 1 : 0
                return work(&folder)
            }
        }
    }
    #endif

    // MARK: Settings

    /// What `/indium/settings` of a root has: each value as text, nothing after it. nil: none of that name.
    func setting(_ name: String, _ value: Data?, in root: String) throws {
        #if canImport(CIndiumLinux)
        let result = value.map { value in value.withUnsafeBytes { ilx_setting(root, name, $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1), value.count) } }
            ?? ilx_setting(root, name, nil, 0)
        _ = try Self.check(result, name)
        #endif
    }

    // MARK: Handles

    /// What the program of a container has, which it may mount itself: `mount -t indium <id> <folder>`.
    private static let handles = Handles()
    private final class Handles: @unchecked Sendable {
        private let lock = NSLock()
        private var tables: [Int32: HandleFiles] = [:]
        subscript(_ container: Int32) -> HandleFiles? {
            get { lock.withLock { tables[container] } }
            set { lock.withLock { tables[container] = newValue } }
        }
    }

    /// - Parameter files: nil: the program is over.
    func setHandles(_ files: HandleFiles?, for container: Int32) { Self.handles[container] = files }

    /// The program has it no more: nothing is reached any more where it mounted it.
    func unmountHandle(_ id: String, of container: Int32) {
        #if canImport(CIndiumLinux)
        ilx_unmount_handle(container, id)
        #endif
    }

    /// Asked by the kernel, on the container's thread. The same table as for the functions of the handle (`HandleFiles`), so nothing
    /// can be mounted that could not be used with those.
    /// (Nothing in the user's folder is touched: a link there leads to a place in the container.)
    private static func answerMounts() {
        #if canImport(CIndiumLinux)
        ilx_set_handles { container, id, answer, tell in
            guard let id, let files = LinuxBackend.handles[container] else { return -2 } // ENOENT
            let name = String(cString: id)
            do {
                let (item, folder) = try files.place(name)
                LinuxBackend.withAbilities(of: folder, readOnly: !item.writable) { tell?(answer, folder.path, &$0) }
                return 0
            } catch { return files[name] == nil ? -2 : -6 } // ENXIO: its disk is not connected
        }
        #endif
    }

    /// The host folder shown at `path` has another place now.
    func moved(_ host: URL, in root: String, at path: String) throws {
        #if canImport(CIndiumLinux)
        _ = try Self.check(ilx_mount_moved(root, path, host.path))
        #endif
    }

    func unmount(_ path: String, in root: String) {
        #if canImport(CIndiumLinux)
        _ = ilx_umount(root, path)
        #endif
    }

    struct NetworkFlags: OptionSet, Sendable {
        let rawValue: UInt32
        static let tcp = NetworkFlags(rawValue: 1 << 0)
        static let udp = NetworkFlags(rawValue: 1 << 1)
        static let listen = NetworkFlags(rawValue: 1 << 2)
        static let anyHost = NetworkFlags(rawValue: 1 << 3)
        /// Not of the network: /dev/video0 and /dev/video1.
        static let video = NetworkFlags(rawValue: 1 << 8)
    }

    /// What /dev/video0 and /dev/video1 do: a `struct ilx_video` that stays (`FFmpeg.videoDevices`). Before anything runs.
    public func setVideo(_ devices: UnsafeRawPointer) {
        #if canImport(CIndiumLinux)
        ilx_set_video(devices.assumingMemoryBound(to: ilx_video.self))
        #endif
    }

    /// Starts the container's first process; its output goes to `output` (a pipe's write end).
    func start(_ number: Int32, for label: RunLabel = RunLabel("linux"), network: NetworkFlags, root: String, argv: [String], env: [String], output: Int32) throws -> Int32 {
        #if canImport(CIndiumLinux)
        func cStrings(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] { strings.map { strdup($0) } + [nil] }
        let args = cStrings(argv), envp = cStrings(env)
        defer {
            args.forEach { free($0) }
            envp.forEach { free($0) }
        }
        CrashRecorder.container(number, label)
        let result = args.map { UnsafePointer($0) }.withUnsafeBufferPointer { a in
            envp.map { UnsafePointer($0) }.withUnsafeBufferPointer { e in
                ilx_start(number, network.rawValue, root, "/", a.baseAddress, e.baseAddress, output, output)
            }
        }
        return try Self.check(result, argv.first ?? "")
        #else
        throw LinuxError(19)
        #endif
    }

    /// A stream to a port a program of the container listens on (AF_VSOCK); nil while none does.
    func connect(_ number: Int32, port: Int) -> Int32? {
        #if canImport(CIndiumLinux)
        let fd = ilx_connect(number, UInt32(clamping: port))
        return fd < 0 ? nil : fd
        #else
        nil
        #endif
    }

    /// Signals every process of the container; how many got it.
    @discardableResult
    func signal(_ number: Int32, _ signal: Int32) -> Int32 {
        #if canImport(CIndiumLinux)
        ilx_signal(number, signal)
        #else
        0
        #endif
    }

    func count(_ number: Int32) -> Int32 {
        #if canImport(CIndiumLinux)
        ilx_count(number)
        #else
        0
        #endif
    }

    /// The app was suspended, and iOS may have taken the containers' sockets back: those that listen, and the UDP
    /// sockets bound to a port, are put back as they were (the fork's fs/sockrestart.h). What it did.
    @discardableResult
    public func socketsMayBeTakenBack() -> (replaced: Int, failed: Int) {
        #if canImport(CIndiumLinux)
        var failed: Int32 = 0
        let replaced = ilx_sockets_resume(&failed)
        return (Int(replaced), Int(failed))
        #else
        return (0, 0)
        #endif
    }
}
