import DMCore
import Foundation
#if canImport(CIndiumLinux)
import CFirewall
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
        let names: [Int32: String] = [1: "沒有權限", 2: "找不到檔案", 5: "輸入輸出錯誤", 7: "參數太長",
                                      12: "記憶體不足", 13: "存取被拒", 17: "已經存在", 19: "Linux 環境沒有啟動",
                                      20: "不是資料夾", 22: "參數錯誤", 27: "檔案太大", 36: "路徑太長"]
        let what = names[code] ?? "錯誤 \(code)"
        return message.isEmpty ? "Linux 環境：\(what)" : "Linux 環境：\(what)（\(message)）"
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

    private let queue = DispatchQueue(label: "indium.linux.backend", qos: .userInitiated)
    private let lock = NSLock()
    private var booted = false
    private var numbers: Set<Int32> = []
    private var exits: [Int32: @Sendable (Int32) -> Void] = [:]

    private init() {}

    /// Runs a backend call on its queue.
    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private static func check(_ result: Int32, _ message: String = "") throws -> Int32 {
        if result < 0 { throw LinuxError(-result, message) }
        return result
    }

    /// Boots on the filesystem in `folder`; sockets the guests make go under `temporary`.
    func boot(folder: URL, temporary: URL) throws {
        #if canImport(CIndiumLinux)
        if lock.withLock({ booted }) { return }
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        _ = try Self.check(ilx_boot(folder.path, temporary.path, { _, container, _, status in
            LinuxBackend.shared.exited(container, status)
        }, nil))
        lock.withLock { booted = true }
        #else
        throw LinuxError(19, "這個平台沒有 Linux 環境")
        #endif
    }

    /// The containers' sockets ask the app's firewall (`Firewall.shared`), and what they ask on port
    /// 53 is answered here, where names are checked. Again whenever the app comes to the front: the
    /// system may have taken the name server's sockets back.
    func watchNetwork() {
        #if canImport(CIndiumLinux)
        ilx_set_firewall { indium_fw_check($0, $1, $2, $3) }
        LinuxNameServer.shared.start()
        #endif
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
        lock.withLock {
            numbers.remove(number)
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

    // MARK: Calls (on the queue)

    func importArchive(_ archive: URL, into guest: String) throws {
        #if canImport(CIndiumLinux)
        var message = [CChar](repeating: 0, count: 512)
        let result = ilx_import_archive(archive.path, guest, &message, message.count)
        _ = try Self.check(result, String(cString: message))
        #endif
    }

    func removeTree(_ guest: String) throws {
        #if canImport(CIndiumLinux)
        _ = try Self.check(ilx_remove_tree(guest))
        #endif
    }

    func prepareRoot(_ root: String) throws {
        #if canImport(CIndiumLinux)
        _ = try Self.check(ilx_prepare_root(root))
        #endif
    }

    /// Symbolic links cannot be made there: the app follows paths in it too (`EngineFolder`).
    func mount(_ host: URL, at guest: String) throws {
        #if canImport(CIndiumLinux)
        EngineFolder.removeLinks(in: host)
        _ = try Self.check(ilx_mount(host.path, guest))
        #endif
    }

    /// The host folder shown at `guest` has another place now.
    func moved(_ host: URL, at guest: String) throws {
        #if canImport(CIndiumLinux)
        _ = try Self.check(ilx_mount_moved(host.path, guest))
        #endif
    }

    func unmount(_ guest: String) {
        #if canImport(CIndiumLinux)
        _ = ilx_umount(guest)
        #endif
    }

    struct NetworkFlags: OptionSet, Sendable {
        let rawValue: UInt32
        static let tcp = NetworkFlags(rawValue: 1 << 0)
        static let udp = NetworkFlags(rawValue: 1 << 1)
        static let listen = NetworkFlags(rawValue: 1 << 2)
        static let anyHost = NetworkFlags(rawValue: 1 << 3)
    }

    /// Starts the container's first process; its output goes to `output` (a pipe's write end).
    func start(_ number: Int32, network: NetworkFlags, root: String, argv: [String], env: [String], output: Int32) throws -> Int32 {
        #if canImport(CIndiumLinux)
        func cStrings(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] { strings.map { strdup($0) } + [nil] }
        let args = cStrings(argv), envp = cStrings(env)
        defer {
            args.forEach { free($0) }
            envp.forEach { free($0) }
        }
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
}
