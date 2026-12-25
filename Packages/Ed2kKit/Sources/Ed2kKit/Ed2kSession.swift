import CFirewall
import DMCore
import Ed2k
import Foundation

/// How the engine runs (the settings of `builtin/ed2k`).
public struct Ed2kSettings: Hashable, Sendable, Encodable {
    public var nick = "Indium"
    /// 0: the engine's own choice, kept in its folder.
    public var port = 0
    public var kad = true
    /// KiB a second; 0: no limit.
    public var downloadLimit = 0
    public var uploadLimit = 0
    public var maxConnections = 200
    /// Peers on the local network are left out (other clients announce such addresses by mistake).
    public var filterLAN = true

    public init() {}

    public init(settings: [String: JSONValue]) {
        func number(_ name: String) -> Int { settings[name]?.numberValue.map { max(0, Int($0)) } ?? 0 }
        downloadLimit = number("downloadLimit")
        uploadLimit = number("uploadLimit")
        port = (1024...65535).contains(number("port")) ? number("port") : 0
        if number("maxConnections") > 0 { maxConnections = number("maxConnections") }
        if case .bool(let on)? = settings["kad"] { kad = on }
    }
}

struct Ed2kDownload: Decodable, Hashable, Sendable {
    var hash: String
    var name: String
    var size: Int64
    var completed: Int64
    /// "downloading", "paused", "stopped", "no_space", "error" or "complete".
    var status: String
    var sources: Int
    var transferring: Int
    var rate: Int64
}

struct Ed2kStatus: Decodable, Sendable {
    var downloads: [Ed2kDownload]
    /// The server we are logged in to.
    var server: String?
    var kad: Bool
    var port: Int
    /// Nobody can connect to us (a "low id"): fewer sources.
    var low: Bool
}

struct Ed2kEvent: Decodable, Sendable {
    var event: String
    var download: Ed2kDownload?
    var file: String?
    var reason: String?
    var text: String?
}

/// njMule's engine, of which there is one. Its calls wait for it: they are made on a queue of their own, in order.
final class Ed2kSession: @unchecked Sendable {
    static let shared = Ed2kSession()
    static let rules = LibraryRules(scope: INDIUM_FW_ED2K)

    static func socketsMayBeTakenBack() { edk_gate_resume() }

    private let queue = DispatchQueue(label: "indium.ed2k")
    private let lock = NSLock()
    /// The files that have rules of their own: hash -> scopes.
    private var held: [Data: [Int32]] = [:]
    private var handler: (@Sendable (Ed2kEvent) -> Void)?

    private init() {
        edk_gate_set(edk_gate_hooks(
            check: { indium_fw_check(INDIUM_FW_ED2K, $0, $1, $2, $3) },
            allows_name: { Ed2kSession.rules.mayLookUp(String(cString: $0!)) ? 1 : 0 },
            found: { Ed2kSession.rules.found(String(cString: $0!), $1!) }))
    }

    func onEvent(_ handler: (@Sendable (Ed2kEvent) -> Void)?) { lock.withLock { self.handler = handler } }

    // MARK: Rules of single files

    /// False: there is no room for them, the file must not be downloaded.
    func hold(_ hash: Data, to rules: [FirewallRules]) -> Bool {
        guard let scopes = Self.rules.take(rules) else { return false }
        let old = lock.withLock { () -> [Int32] in
            defer { held[hash] = scopes.isEmpty ? nil : scopes }
            return held[hash] ?? []
        }
        Self.rules.give(back: old)
        return true
    }

    /// A peer of a file, asked by the engine before it becomes a source: its address, or a name a link gave.
    fileprivate func allows(_ hash: Data, _ family: Int32, _ address: UnsafePointer<UInt8>?, _ host: String?, _ port: UInt16) -> Bool {
        guard let scopes = lock.withLock({ held[hash] }) else { return true }
        guard let address else {
            guard let host else { return false }
            if case .refuse = Self.rules.policy(of: scopes).screen(host: host, port: port) { return false }
            return true
        }
        // It may be talked to over TCP and UDP: both have to be allowed.
        return scopes.allSatisfy { scope in
            [INDIUM_FW_TCP, INDIUM_FW_UDP].allSatisfy { indium_fw_allows(scope, Int32(INDIUM_FW_OUTBOUND), Int32($0), family, address, port) != 0 }
        }
    }

    fileprivate func heard(_ json: String) {
        guard let event = try? JSONDecoder().decode(Ed2kEvent.self, from: Data(json.utf8)) else { return }
        lock.withLock { handler }?(event)
    }

    // MARK: The engine

    private func call<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in queue.async { done.resume(returning: CrashRecorder.run(RunLabel(EngineRef.ed2k.id), work)) } }
    }

    private static func take(_ string: UnsafeMutablePointer<CChar>?) -> String? {
        guard let string else { return nil }
        defer { edk_free(string) }
        return String(cString: string)
    }

    private static func json(_ settings: Ed2kSettings) -> String {
        (try? JSONEncoder().encode(settings)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// Starts it, unless it runs, and connects. Throws what went wrong.
    func start(folder: URL, settings: Ed2kSettings) async throws {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let real = folder.resolvingSymlinksInPath()
        let failure = await call { () -> String? in
            for path in Set([folder.path, real.path]) + (real.path.hasPrefix("/private") ? [] : ["/private" + real.path]) { edk_gate_allow_folder(path) }
            return Self.take(edk_start(real.path, Self.json(settings), edk_hooks(
                allows: { hash, family, address, host, port in
                    Ed2kSession.shared.allows(Data(bytes: hash!, count: 16), family, address, host.map { String(cString: $0) }, port) ? 1 : 0
                },
                event: { Ed2kSession.shared.heard(String(cString: $0!)) })))
        }
        if let failure { throw UserFacingError(L("The ed2k engine couldn't start: \(failure)")) }
    }

    func connect() async { _ = await call { Self.take(edk_connect()) } }
    func stop() { queue.async { edk_stop() } }
    func finished() async { await call {} }
    func apply(_ settings: Ed2kSettings) { queue.async { edk_settings(Self.json(settings)) } }
    func add(_ link: String) async -> String? { await call { Self.take(edk_add(link)) } }
    func pause(_ hash: Data) { queue.async { hash.withUnsafeBytes { edk_pause($0.bindMemory(to: UInt8.self).baseAddress!) } } }
    func remove(_ hash: Data) { queue.async { hash.withUnsafeBytes { edk_remove($0.bindMemory(to: UInt8.self).baseAddress!) } } }

    func addSource(_ hash: Data, _ address: String) async -> Bool {
        await call { hash.withUnsafeBytes { edk_add_source($0.bindMemory(to: UInt8.self).baseAddress!, address) != 0 } }
    }

    /// For tests: a mistake in one of the engine's own tasks.
    func breakIt() async { await call { edk_break() } }

    func status() async -> Ed2kStatus? {
        await call { Self.take(edk_status()) }.flatMap { try? JSONDecoder().decode(Ed2kStatus.self, from: Data($0.utf8)) }
    }
}

extension Ed2kLink {
    var hashBytes: Data {
        Data(stride(from: 0, to: 32, by: 2).map { UInt8(hash[hash.index(hash.startIndex, offsetBy: $0)..<hash.index(hash.startIndex, offsetBy: $0 + 2)], radix: 16)! })
    }
}
