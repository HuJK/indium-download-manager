import CFirewall
import CLibTorrent
import Foundation

/// A torrent inside one `TorrentSession`. Assigned by the bridge, never reused within a session.
public typealias TorrentID = Int64

public enum TorrentError: Error, LocalizedError, Sendable, Equatable {
    /// libtorrent could not start a session.
    case session(String)
    /// The magnet link, .torrent file or resume data could not be used.
    case invalidTorrent(String)
    /// The torrent is already in the session (as the given torrent).
    case duplicate(TorrentID)
    /// The torrent is already a task (TorrentEngine).
    case alreadyAdded(UUID)
    case sessionClosed

    public var errorDescription: String? {
        switch self {
        case .session(let message): return "無法啟動 BitTorrent：\(message)"
        case .invalidTorrent(let message): return "無效的種子：\(message)"
        case .duplicate, .alreadyAdded: return "這個種子已經在下載列表裡了"
        case .sessionClosed: return "BitTorrent 已經關閉"
        }
    }
}

/// Session-wide libtorrent settings.
public struct TorrentSettings: Sendable, Equatable {
    public enum DiskIO: Sendable, Equatable {
        /// Plain file I/O. No large memory maps, so it is the safe choice on iOS (default).
        case posix
        /// libtorrent 2.0's memory-mapped backend: faster, but maps whole files.
        case mmap
    }

    /// libtorrent `listen_interfaces`. Port 0 picks a random port.
    public var listenInterfaces: String
    public var enableDHT: Bool
    public var enableLSD: Bool
    public var enableUPnP: Bool
    public var enableNATPMP: Bool
    /// Watch for IP address changes to re-open listen sockets.
    public var enableIPNotifier: Bool
    /// Bytes per second, 0 = unlimited. Peers on the local network are exempt unless
    /// `rateLimitLocalPeers` is set.
    public var downloadRateLimit: Int
    public var uploadRateLimit: Int
    public var rateLimitLocalPeers: Bool
    /// 0 keeps libtorrent's default.
    public var connectionsLimit: Int
    /// Torrents downloading / seeding at the same time (libtorrent's queue); 0 = default, -1 = unlimited.
    public var activeDownloads: Int
    public var activeSeeds: Int
    public var diskIO: DiskIO
    /// nil keeps libtorrent's ("libtorrent/2.0.x").
    public var userAgent: String?
    public var peerFingerprint: String?
    /// PEM file of the CAs trusted for HTTPS trackers and web seeds. Defaults to the Mozilla CA
    /// bundle shipped with TorrentKit. iOS has no system CA file for OpenSSL to find, so nil
    /// (the environment's SSL_CERT_FILE, if any) fails every HTTPS tracker on a device.
    /// Process wide in effect: see `ltb_session_config.ca_file`.
    public var caCertificates: URL?

    public init(listenInterfaces: String = "0.0.0.0:0,[::]:0",
                enableDHT: Bool = true, enableLSD: Bool = true, enableUPnP: Bool = true, enableNATPMP: Bool = true,
                enableIPNotifier: Bool = true,
                downloadRateLimit: Int = 0, uploadRateLimit: Int = 0, rateLimitLocalPeers: Bool = false,
                connectionsLimit: Int = 0, activeDownloads: Int = 0, activeSeeds: Int = 0,
                diskIO: DiskIO = .posix, userAgent: String? = nil, peerFingerprint: String? = nil,
                caCertificates: URL? = TorrentSettings.bundledCACertificates) {
        self.listenInterfaces = listenInterfaces
        self.enableDHT = enableDHT
        self.enableLSD = enableLSD
        self.enableUPnP = enableUPnP
        self.enableNATPMP = enableNATPMP
        self.enableIPNotifier = enableIPNotifier
        self.downloadRateLimit = downloadRateLimit
        self.uploadRateLimit = uploadRateLimit
        self.rateLimitLocalPeers = rateLimitLocalPeers
        self.connectionsLimit = connectionsLimit
        self.activeDownloads = activeDownloads
        self.activeSeeds = activeSeeds
        self.diskIO = diskIO
        self.userAgent = userAgent
        self.peerFingerprint = peerFingerprint
        self.caCertificates = caCertificates
    }

    /// Mozilla's CA certificates as extracted by curl (https://curl.se/docs/caextract.html);
    /// refresh with scripts/update-ca-bundle.sh.
    public static var bundledCACertificates: URL? {
        Bundle.module.url(forResource: "cacert", withExtension: "pem")
    }

    /// Defaults for real use: random port on every interface, DHT, LSD, UPnP and NAT-PMP on.
    public static let `default` = TorrentSettings()

    /// No DHT, LSD, UPnP, NAT-PMP or IP notifier; listens on `host` only (tests, bt-seed).
    public static func localOnly(host: String = "127.0.0.1", port: Int = 0) -> TorrentSettings {
        let address = host.contains(":") ? "[\(host)]" : host
        return TorrentSettings(listenInterfaces: "\(address):\(port)", enableDHT: false, enableLSD: false,
                               enableUPnP: false, enableNATPMP: false, enableIPNotifier: false)
    }
}

/// One file of a torrent, as libtorrent sees it (renames applied).
public struct TorrentFile: Sendable, Equatable {
    public var index: Int
    /// Relative to the torrent's save path, "/" separators. Multi-file torrents start with the torrent's name.
    public var path: String
    public var size: Int64
    /// BEP 47 padding: not a real file, never written.
    public var isPad: Bool
}

public struct TorrentStatus: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case checkingFiles, downloadingMetadata, downloading, finished, seeding, checkingResumeData
    }

    public var torrent: TorrentID
    public var state: State
    public var hasMetadata: Bool
    /// The torrent's own pause flag (a paused session does not set it).
    public var isPaused: Bool
    public var isAutoManaged: Bool
    /// Every wanted piece is downloaded.
    public var isFinished: Bool
    public var isSeeding: Bool
    public var needSaveResume: Bool
    public var isMovingStorage: Bool
    public var error: String?
    public var progress: Double
    public var totalWanted: Int64
    public var totalWantedDone: Int64
    public var allTimeDownload: Int64
    public var allTimeUpload: Int64
    /// Payload bytes per second.
    public var downloadRate: Int
    public var uploadRate: Int
    public var peers: Int
    public var seeds: Int

    public var isChecking: Bool { state == .checkingFiles || state == .checkingResumeData }
}

public struct TorrentAlert: Sendable {
    public enum Kind: Sendable, Equatable {
        case added, metadataReceived, metadataFailed, finished, fileCompleted, stateChanged, checked
        case paused, resumed, resumeData, resumeDataFailed, storageMoved, storageMoveFailed
        case fileRenamed, fileRenameFailed, torrentError, fileError, removed, deleted, deleteFailed
        case listenSucceeded, listenFailed, trackerError, other
    }

    public var kind: Kind
    /// 0 for session alerts.
    public var torrent: TorrentID
    public var fileIndex: Int?
    public var port: Int
    public var errorCode: Int
    public var error: String?
    /// File, save path, tracker URL or address, depending on the kind.
    public var path: String?
    public var message: String
    /// Bencoded resume data (`.resumeData`).
    public var data: Data?
}

/// Parameters for `TorrentSession.add`.
public struct TorrentAddParams: Sendable {
    public var magnet: String?
    public var torrentData: Data?
    public var resumeData: Data?
    /// Directory the torrent's paths are relative to (overrides the resume data's).
    public var savePath: String
    /// Add stopped and outside the auto-managed queue.
    public var paused: Bool
    /// Trust that the data is complete; pieces are checked lazily when uploaded.
    public var seedMode: Bool
    /// Bytes per second for this torrent only (local peers included), 0 = unlimited.
    public var downloadLimit: Int
    public var uploadLimit: Int
    /// File index -> path relative to savePath, applied at add time without touching the disk.
    public var renamedFiles: [Int: String]
    /// Initial priority per file index (0 = skip, 4 = default); later files keep the default.
    public var filePriorities: [UInt8]

    public init(magnet: String? = nil, torrentData: Data? = nil, resumeData: Data? = nil, savePath: String,
                paused: Bool = false, seedMode: Bool = false, downloadLimit: Int = 0, uploadLimit: Int = 0,
                renamedFiles: [Int: String] = [:], filePriorities: [UInt8] = []) {
        self.magnet = magnet
        self.torrentData = torrentData
        self.resumeData = resumeData
        self.savePath = savePath
        self.paused = paused
        self.seedMode = seedMode
        self.downloadLimit = downloadLimit
        self.uploadLimit = uploadLimit
        self.renamedFiles = renamedFiles
        self.filePriorities = filePriorities
    }
}

/// A libtorrent session. A thin, thread-safe wrapper over the C bridge; `TorrentEngine` builds
/// the task model on top of it. Tests and bt-seed use it directly to seed existing data.
public final class TorrentSession: @unchecked Sendable {
    private var raw: OpaquePointer?
    private let lock = NSRecursiveLock()
    private var notifyBox: NotifyBox?

    /// libtorrent's sockets ask the app's firewall (DMCore's `Firewall`), in every session.
    private static let firewall: Void = ltb_set_firewall { indium_fw_check($0, $1, $2, $3) }

    public init(settings: TorrentSettings = .default) throws {
        _ = Self.firewall
        var created: OpaquePointer?
        let message = Self.withConfig(settings) { cfg in
            withErrorBuffer { err, len in created = ltb_session_create(&cfg, err, len) }
        }
        guard let created else { throw TorrentError.session(message) }
        raw = created
    }

    /// The bridge's config for `settings`; its strings stay valid only inside `body`.
    private static func withConfig<T>(_ settings: TorrentSettings, _ body: (inout ltb_session_config) -> T) -> T {
        var cfg = ltb_session_config()
        ltb_session_config_init(&cfg)
        cfg.enable_dht = settings.enableDHT
        cfg.enable_lsd = settings.enableLSD
        cfg.enable_upnp = settings.enableUPnP
        cfg.enable_natpmp = settings.enableNATPMP
        cfg.enable_ip_notifier = settings.enableIPNotifier
        cfg.download_rate_limit = Int32(clamping: settings.downloadRateLimit)
        cfg.upload_rate_limit = Int32(clamping: settings.uploadRateLimit)
        cfg.rate_limit_local_peers = settings.rateLimitLocalPeers
        cfg.connections_limit = Int32(clamping: settings.connectionsLimit)
        cfg.active_downloads = Int32(clamping: settings.activeDownloads)
        cfg.active_seeds = Int32(clamping: settings.activeSeeds)
        cfg.disk_io = settings.diskIO == .mmap ? LTB_DISK_IO_MMAP : LTB_DISK_IO_POSIX
        let strings = CStrings([settings.listenInterfaces, settings.userAgent, settings.peerFingerprint,
                                settings.caCertificates?.path])
        defer { strings.free() }
        cfg.listen_interfaces = strings[0]
        cfg.user_agent = strings[1]
        cfg.peer_fingerprint = strings[2]
        cfg.ca_file = strings[3]
        return body(&cfg)
    }

    /// Changes a running session: listen interfaces, DHT, LSD, UPnP, NAT-PMP, the IP notifier, rate
    /// limits, connections limit and queue sizes. `diskIO`, `rateLimitLocalPeers`, `userAgent`,
    /// `peerFingerprint` and `caCertificates` only take effect in a new session.
    public func apply(_ settings: TorrentSettings) {
        withSession(()) { s in Self.withConfig(settings) { cfg in ltb_session_apply_config(s, &cfg) } }
    }

    deinit { shutdown() }

    /// Stops libtorrent (blocking, about a second at most when trackers are involved). Idempotent.
    public func shutdown() {
        lock.lock()
        let s = raw
        raw = nil
        lock.unlock()
        guard let s else { return }
        ltb_session_destroy(s)
        notifyBox = nil
    }

    public var isClosed: Bool { withSession(true) { _ in false } }

    private func withSession<T>(_ fallback: T, _ body: (OpaquePointer) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let raw else { return fallback }
        return try body(raw)
    }

    // MARK: Session

    public static var libtorrentVersion: String { String(cString: ltb_version()) }
    /// e.g. "OpenSSL 3.5.10 1 Dec 2026".
    public static var tlsVersion: String { String(cString: ltb_tls_version()) }

    /// The TCP port the session listens on (0 until listening).
    public var listenPort: Int { withSession(0) { Int(ltb_session_listen_port($0)) } }

    public func pause() { withSession(()) { ltb_session_pause($0) } }
    public func resume() { withSession(()) { ltb_session_resume($0) } }
    public var isPaused: Bool { withSession(false) { ltb_session_is_paused($0) } }

    public func setRateLimits(download: Int, upload: Int) {
        withSession(()) { ltb_session_set_rate_limits($0, Int32(clamping: download), Int32(clamping: upload)) }
    }

    /// `handler` runs on a libtorrent thread whenever alerts become available. It must not call
    /// into the session; hop to another queue and call `popAlerts()` there.
    public func setAlertNotify(_ handler: (@Sendable () -> Void)?) {
        withSession(()) { s in
            if let handler {
                let box = NotifyBox(handler)
                ltb_session_set_alert_notify(s, { ctx in
                    guard let ctx else { return }
                    Unmanaged<NotifyBox>.fromOpaque(ctx).takeUnretainedValue().handler()
                }, Unmanaged.passUnretained(box).toOpaque())
                notifyBox = box // keep alive until replaced (libtorrent drops the old callback first)
            } else {
                ltb_session_set_alert_notify(s, nil, nil)
                notifyBox = nil
            }
        }
    }

    public func popAlerts() -> [TorrentAlert] {
        var alerts: [TorrentAlert] = []
        withSession(()) { s in
            withUnsafeMutablePointer(to: &alerts) { list in
                ltb_session_pop_alerts(s, { alert, ctx in
                    guard let alert, let ctx else { return }
                    ctx.assumingMemoryBound(to: [TorrentAlert].self).pointee.append(TorrentAlert(alert.pointee))
                }, list)
            }
        }
        return alerts
    }

    /// Blocks up to `timeout` for an alert. True if one is waiting.
    @discardableResult
    public func waitForAlert(timeout: TimeInterval) -> Bool {
        withSession(false) { ltb_session_wait_for_alert($0, Int32(clamping: Int(timeout * 1000))) }
    }

    // MARK: Torrents

    public func add(_ params: TorrentAddParams) throws -> TorrentID {
        try withSession(nil as TorrentID?) { s in
            let renames = params.renamedFiles.sorted { $0.key < $1.key }
            let strings = CStrings([params.magnet, params.savePath] + renames.map { $0.value })
            defer { strings.free() }
            var indices = renames.map { Int32(clamping: $0.key) }
            var renamePaths: [UnsafePointer<CChar>?] = (0..<renames.count).map { strings[2 + $0] }
            var existing: TorrentID = 0
            var id: TorrentID = 0
            let torrent = params.torrentData ?? Data()
            let resume = params.resumeData ?? Data()
            var priorities = params.filePriorities
            let message = priorities.withUnsafeMutableBufferPointer { priorityBuffer in torrent.withUnsafeBytes { torrentBytes in
                resume.withUnsafeBytes { resumeBytes in
                    indices.withUnsafeMutableBufferPointer { indexBuffer in
                        renamePaths.withUnsafeMutableBufferPointer { pathBuffer in
                            withErrorBuffer { err, len in
                                var p = ltb_add_params()
                                p.magnet_uri = strings[0]
                                p.save_path = strings[1]
                                if params.torrentData != nil {
                                    p.torrent_data = torrentBytes.bindMemory(to: UInt8.self).baseAddress
                                    p.torrent_len = torrentBytes.count
                                }
                                if params.resumeData != nil {
                                    p.resume_data = resumeBytes.bindMemory(to: UInt8.self).baseAddress
                                    p.resume_len = resumeBytes.count
                                }
                                p.paused = params.paused
                                p.seed_mode = params.seedMode
                                p.download_limit = Int32(clamping: params.downloadLimit)
                                p.upload_limit = Int32(clamping: params.uploadLimit)
                                p.rename_indices = UnsafePointer(indexBuffer.baseAddress)
                                p.rename_paths = UnsafePointer(pathBuffer.baseAddress)
                                p.num_renames = Int32(renames.count)
                                p.file_priorities = UnsafePointer(priorityBuffer.baseAddress)
                                p.num_file_priorities = Int32(priorityBuffer.count)
                                id = ltb_add_torrent(s, &p, &existing, err, len)
                            }
                        }
                    }
                }
            } }
            if id != 0 { return id }
            if existing != 0 { throw TorrentError.duplicate(existing) }
            throw TorrentError.invalidTorrent(message)
        } ?? { throw TorrentError.sessionClosed }()
    }

    public func remove(_ torrent: TorrentID, deleteFiles: Bool = false) {
        withSession(()) { _ = ltb_torrent_remove($0, torrent, deleteFiles) }
    }

    public func pause(_ torrent: TorrentID) { withSession(()) { ltb_torrent_pause($0, torrent) } }
    public func resume(_ torrent: TorrentID) { withSession(()) { ltb_torrent_resume($0, torrent) } }
    public func forceRecheck(_ torrent: TorrentID) { withSession(()) { ltb_torrent_force_recheck($0, torrent) } }

    /// Answered by a `.resumeData` or `.resumeDataFailed` alert. False if the torrent is unknown.
    @discardableResult
    public func saveResumeData(_ torrent: TorrentID, onlyIfModified: Bool = false) -> Bool {
        withSession(false) { ltb_torrent_save_resume_data($0, torrent, onlyIfModified) }
    }

    @discardableResult
    public func connectPeer(_ torrent: TorrentID, host: String, port: Int) -> Bool {
        withSession(false) { s in host.withCString { ltb_torrent_connect_peer(s, torrent, $0, Int32(port)) } }
    }

    public func setLimits(_ torrent: TorrentID, download: Int, upload: Int) {
        withSession(()) { ltb_torrent_set_limits($0, torrent, Int32(clamping: download), Int32(clamping: upload)) }
    }

    /// Downloads pieces in order (to play while downloading) instead of rarest first.
    public func setSequential(_ torrent: TorrentID, _ sequential: Bool) {
        withSession(()) { ltb_torrent_set_sequential($0, torrent, sequential) }
    }

    /// Adds trackers in `tier`; ones the torrent already has are skipped. Returns how many were added.
    @discardableResult
    public func addTrackers(_ torrent: TorrentID, _ urls: [String], tier: Int = 0) -> Int {
        guard !urls.isEmpty else { return 0 }
        return withSession(0) { s in
            let strings = CStrings(urls)
            defer { strings.free() }
            let pointers = (0..<urls.count).map { strings[$0] }
            return Int(pointers.withUnsafeBufferPointer {
                ltb_torrent_add_trackers(s, torrent, $0.baseAddress, Int32(urls.count), Int32(clamping: tier))
            })
        }
    }

    @discardableResult
    public func renameFile(_ torrent: TorrentID, index: Int, to path: String) -> Bool {
        withSession(false) { s in path.withCString { ltb_torrent_rename_file(s, torrent, Int32(index), $0) } }
    }

    /// Sets every file's priority by index (0 = skip, 4 = default). False without metadata.
    @discardableResult
    public func prioritizeFiles(_ torrent: TorrentID, _ priorities: [UInt8]) -> Bool {
        withSession(false) { s in
            priorities.withUnsafeBufferPointer { ltb_torrent_prioritize_files(s, torrent, $0.baseAddress, Int32($0.count)) }
        }
    }

    /// Priority per file index; nil until the metadata is known.
    public func filePriorities(_ torrent: TorrentID) -> [UInt8]? {
        withSession(nil) { s in
            var buffer = [UInt8](repeating: 0, count: 256)
            var total = buffer.withUnsafeMutableBufferPointer {
                ltb_torrent_file_priorities(s, torrent, $0.baseAddress, Int32($0.count))
            }
            if total < 0 { return nil }
            if Int(total) > buffer.count {
                buffer = [UInt8](repeating: 0, count: Int(total))
                total = buffer.withUnsafeMutableBufferPointer {
                    ltb_torrent_file_priorities(s, torrent, $0.baseAddress, Int32($0.count))
                }
                if total < 0 { return nil }
            }
            return Array(buffer.prefix(min(Int(total), buffer.count)))
        }
    }

    /// Moves the files; refuses (`.storageMoveFailed`) instead of overwriting existing files.
    @discardableResult
    public func moveStorage(_ torrent: TorrentID, to path: String) -> Bool {
        withSession(false) { s in path.withCString { ltb_torrent_move_storage(s, torrent, $0) } }
    }

    public func status(_ torrent: TorrentID) -> TorrentStatus? {
        withSession(nil) { s in
            var st = ltb_status()
            return ltb_torrent_status(s, torrent, &st) ? TorrentStatus(st) : nil
        }
    }

    /// Every torrent's status in one round trip.
    public func statuses() -> [TorrentStatus] {
        var list: [TorrentStatus] = []
        withSession(()) { s in
            withUnsafeMutablePointer(to: &list) { ptr in
                ltb_session_statuses(s, { st, ctx in
                    guard let st, let ctx else { return }
                    ctx.assumingMemoryBound(to: [TorrentStatus].self).pointee.append(TorrentStatus(st.pointee))
                }, ptr)
            }
        }
        return list
    }

    /// nil until the metadata is known.
    public func files(_ torrent: TorrentID) -> [TorrentFile]? {
        var list: [TorrentFile] = []
        let ok = withSession(false) { s in
            withUnsafeMutablePointer(to: &list) { ptr in
                ltb_torrent_files(s, torrent, { index, path, size, pad, ctx in
                    guard let ctx else { return }
                    let file = TorrentFile(index: Int(index), path: path.map { String(cString: $0) } ?? "",
                                           size: size, isPad: pad)
                    ctx.assumingMemoryBound(to: [TorrentFile].self).pointee.append(file)
                }, ptr)
            }
        }
        return ok ? list : nil
    }

    /// Downloaded bytes per file index (pad files included); nil until the metadata is known.
    public func fileProgress(_ torrent: TorrentID, expectedCount: Int = 64) -> [Int64]? {
        withSession(nil) { s in
            var buffer = [Int64](repeating: 0, count: max(1, expectedCount))
            var total = buffer.withUnsafeMutableBufferPointer {
                ltb_torrent_file_progress(s, torrent, $0.baseAddress, Int32(clamping: $0.count))
            }
            if total < 0 { return nil }
            if Int(total) > buffer.count {
                buffer = [Int64](repeating: 0, count: Int(total))
                total = buffer.withUnsafeMutableBufferPointer {
                    ltb_torrent_file_progress(s, torrent, $0.baseAddress, Int32(clamping: $0.count))
                }
                if total < 0 { return nil }
            }
            return Array(buffer.prefix(min(Int(total), buffer.count)))
        }
    }

    public func name(_ torrent: TorrentID) -> String? { withSession(nil) { takeString(ltb_torrent_name($0, torrent)) } }
    public func magnetLink(_ torrent: TorrentID) -> String? { withSession(nil) { takeString(ltb_torrent_magnet($0, torrent)) } }
    public func infoHash(_ torrent: TorrentID) -> String? { withSession(nil) { takeString(ltb_torrent_info_hash($0, torrent)) } }
    public func savePath(_ torrent: TorrentID) -> String? { withSession(nil) { takeString(ltb_torrent_save_path($0, torrent)) } }

    // MARK: Utilities

    /// Validates a magnet link and returns its info hash (hex) and display name.
    public static func parseMagnet(_ uri: String) throws -> (infoHash: String, name: String?) {
        var hash = [CChar](repeating: 0, count: 65)
        var name: UnsafeMutablePointer<CChar>?
        var ok = false
        let message = withErrorBuffer { err, len in
            ok = uri.withCString { u in hash.withUnsafeMutableBufferPointer { ltb_parse_magnet(u, $0.baseAddress, &name, err, len) } }
        }
        guard ok else { throw TorrentError.invalidTorrent(message) }
        return (String(cString: hash), takeString(name))
    }

    /// Builds a .torrent for a file or folder (hidden files skipped). Hybrid v1+v2 unless `v1Only`.
    /// `webSeeds`: BEP 19 URLs, the file's own URL for a single file or the URL of the directory
    /// that holds the folder.
    public static func createTorrent(at url: URL, pieceSize: Int = 0, v1Only: Bool = false,
                                     trackers: [String] = [], webSeeds: [String] = [],
                                     creator: String? = "TorrentKit") throws -> Data {
        let strings = CStrings([url.path, creator] + (trackers + webSeeds).map { Optional($0) })
        defer { strings.free() }
        let trackerPointers: [UnsafePointer<CChar>?] = (0..<trackers.count).map { strings[2 + $0] }
        let seedPointers: [UnsafePointer<CChar>?] = (0..<webSeeds.count).map { strings[2 + trackers.count + $0] }
        var length = 0
        var bytes: UnsafeMutablePointer<UInt8>?
        let message = withErrorBuffer { err, len in
            bytes = trackerPointers.withUnsafeBufferPointer { t in
                seedPointers.withUnsafeBufferPointer { w in
                    ltb_create_torrent(strings[0], Int32(clamping: pieceSize), v1Only,
                                       t.baseAddress, Int32(trackers.count), w.baseAddress, Int32(webSeeds.count),
                                       strings[1], &length, err, len)
                }
            }
        }
        guard let bytes else { throw TorrentError.invalidTorrent(message) }
        defer { ltb_free(bytes) }
        return Data(bytes: bytes, count: length)
    }
}

// MARK: - C helpers

private final class NotifyBox {
    let handler: @Sendable () -> Void
    init(_ handler: @escaping @Sendable () -> Void) { self.handler = handler }
}

/// strdup'ed C strings that stay valid until `free()`. nil stays nil.
private struct CStrings {
    private let pointers: [UnsafeMutablePointer<CChar>?]
    init(_ strings: [String?]) { pointers = strings.map { $0.map { strdup($0) } ?? nil } }
    subscript(i: Int) -> UnsafePointer<CChar>? { pointers[i].map { UnsafePointer($0) } }
    func free() { pointers.forEach { Foundation.free($0) } }
}

private func withErrorBuffer(_ body: (UnsafeMutablePointer<CChar>, Int) -> Void) -> String {
    var buffer = [CChar](repeating: 0, count: 512)
    buffer.withUnsafeMutableBufferPointer { body($0.baseAddress!, $0.count) }
    return String(cString: buffer)
}

private func takeString(_ p: UnsafeMutablePointer<CChar>?) -> String? {
    guard let p else { return nil }
    defer { ltb_free(p) }
    return String(cString: p)
}

private func string<T>(fromTuple tuple: T) -> String {
    withUnsafeBytes(of: tuple) { raw in
        let chars = raw.bindMemory(to: CChar.self)
        let end = chars.firstIndex(of: 0) ?? chars.count
        return String(decoding: raw.prefix(end), as: UTF8.self)
    }
}

extension TorrentAlert {
    init(_ a: ltb_alert) {
        kind = Kind(a.type)
        torrent = a.torrent
        fileIndex = a.file_index >= 0 ? Int(a.file_index) : nil
        port = Int(a.port)
        errorCode = Int(a.error_code)
        let errorText = a.error.map { String(cString: $0) } ?? ""
        error = errorText.isEmpty ? nil : errorText
        let pathText = a.path.map { String(cString: $0) } ?? ""
        path = pathText.isEmpty ? nil : pathText
        message = a.message.map { String(cString: $0) } ?? ""
        data = (a.data != nil && a.data_len > 0) ? Data(bytes: a.data, count: a.data_len) : nil
    }
}

extension TorrentAlert.Kind {
    init(_ t: ltb_alert_type) {
        switch t {
        case LTB_ALERT_ADDED: self = .added
        case LTB_ALERT_METADATA_RECEIVED: self = .metadataReceived
        case LTB_ALERT_METADATA_FAILED: self = .metadataFailed
        case LTB_ALERT_FINISHED: self = .finished
        case LTB_ALERT_FILE_COMPLETED: self = .fileCompleted
        case LTB_ALERT_STATE_CHANGED: self = .stateChanged
        case LTB_ALERT_CHECKED: self = .checked
        case LTB_ALERT_PAUSED: self = .paused
        case LTB_ALERT_RESUMED: self = .resumed
        case LTB_ALERT_RESUME_DATA: self = .resumeData
        case LTB_ALERT_RESUME_DATA_FAILED: self = .resumeDataFailed
        case LTB_ALERT_STORAGE_MOVED: self = .storageMoved
        case LTB_ALERT_STORAGE_MOVE_FAILED: self = .storageMoveFailed
        case LTB_ALERT_FILE_RENAMED: self = .fileRenamed
        case LTB_ALERT_FILE_RENAME_FAILED: self = .fileRenameFailed
        case LTB_ALERT_TORRENT_ERROR: self = .torrentError
        case LTB_ALERT_FILE_ERROR: self = .fileError
        case LTB_ALERT_REMOVED: self = .removed
        case LTB_ALERT_DELETED: self = .deleted
        case LTB_ALERT_DELETE_FAILED: self = .deleteFailed
        case LTB_ALERT_LISTEN_SUCCEEDED: self = .listenSucceeded
        case LTB_ALERT_LISTEN_FAILED: self = .listenFailed
        case LTB_ALERT_TRACKER_ERROR: self = .trackerError
        default: self = .other
        }
    }
}

extension TorrentStatus {
    init(_ s: ltb_status) {
        torrent = s.torrent
        switch s.state {
        case LTB_STATE_CHECKING_FILES: state = .checkingFiles
        case LTB_STATE_DOWNLOADING_METADATA: state = .downloadingMetadata
        case LTB_STATE_FINISHED: state = .finished
        case LTB_STATE_SEEDING: state = .seeding
        case LTB_STATE_CHECKING_RESUME_DATA: state = .checkingResumeData
        default: state = .downloading
        }
        hasMetadata = s.has_metadata
        isPaused = s.paused
        isAutoManaged = s.auto_managed
        isFinished = s.finished
        isSeeding = s.seeding
        needSaveResume = s.need_save_resume
        isMovingStorage = s.moving_storage
        let message = string(fromTuple: s.error)
        error = s.has_error ? (message.isEmpty ? "error" : message) : nil
        progress = Double(s.progress)
        totalWanted = s.total_wanted
        totalWantedDone = s.total_wanted_done
        allTimeDownload = s.all_time_download
        allTimeUpload = s.all_time_upload
        downloadRate = Int(s.download_rate)
        uploadRate = Int(s.upload_rate)
        peers = Int(s.num_peers)
        seeds = Int(s.num_seeds)
    }
}
