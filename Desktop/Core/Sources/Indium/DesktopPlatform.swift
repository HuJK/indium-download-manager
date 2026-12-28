import CIndiumDesktop
import DMCore
import DMCurl
import DMRuntime
import DMSniff
#if canImport(DMMedia)
import DMMedia
#endif
import DMLinux
#if HAS_WEB
import DMSockets
#endif
#if os(Linux)
import DMWebKitGTK
#elseif HAS_WEB
import DMWebView2
#endif
import DMWeb
import Foundation

/// The core's platform on Windows and Linux. What is asked of the system is in CIndiumDesktop.
@MainActor
final class DesktopPlatform: Platform {
    /// Where things are.
    struct Places {
        /// The app's files (App/build.gradle.kts).
        var resources: URL
        /// The portable version, and tests: everything of the app's, and the downloads, in this folder.
        var own: URL?
        #if os(Linux)
        /// The folder with the library for WebKit's web processes (Packages/DMWebKitGTK), and nothing else.
        var webProcess: URL
        #else
        /// The folder of the program, with the libraries.
        var program: URL
        #endif

        /// What there is in one language, as Foundation looks for it: it does not know what language the user reads here.
        func texts(in language: String) -> URL { resources.appendingPathComponent("Languages/\(language)", isDirectory: true) }
    }

    let systemName: String
    let resources: URL?
    let layout: StorageLayout
    let secrets: any SecretStore
    var allowance: Allowance { .unlimited }
    var allowanceChanged: @MainActor () -> Void = {}

    let web: any WebEngine
    let curl: any HTTPTransport
    /// The system's own does not keep to the app's rules.
    var http: any HTTPTransport { curl }
    let sockets: (any SocketCore)? = nil
    #if canImport(DMMedia)
    let media: any MediaCore = FFmpeg()
    #else
    let media: any MediaCore = NoMedia()
    #endif
    let streamTools: any StreamMediaTools = StreamTools()
    private var transferService: HTTPTransferService?

    init(_ places: Places) {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if os(Linux)
        // "Ubuntu 24.04.5 LTS"
        systemName = ProcessInfo.processInfo.operatingSystemVersionString
        #else
        systemName = "Windows \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        #endif
        resources = places.resources
        let support = places.own?.appendingPathComponent("Support", isDirectory: true)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Indium", isDirectory: true)
        layout = StorageLayout(downloadsRoot: places.own?.appendingPathComponent("Downloads", isDirectory: true) ?? Self.downloads, supportRoot: support)
        secrets = ProtectedSecrets(support.appendingPathComponent("secrets", isDirectory: true))
        var options = CurlTransport.Options()
        options.systemProxy = { url in Self.take(indium_system_proxy(url.absoluteString)) ?? "" }
        curl = CurlTransport.guarded(options)
        #if os(Linux)
        let cache = places.own?.appendingPathComponent("Cache", isDirectory: true)
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Indium", isDirectory: true)
        let engine = WebKitGTKEngine(.init(data: support.appendingPathComponent("web", isDirectory: true), cache: cache.appendingPathComponent("web", isDirectory: true), helper: places.webProcess))
        PlayerNetwork.sockets = SocketProxyNetwork(key: SocketProxyKey())
        proxyKey = SocketProxyKey(introduce: { host, leaf in await engine.accept(leaf, for: host) })
        web = engine
        #elseif HAS_WEB
        PlayerNetwork.sockets = SocketProxyNetwork(key: SocketProxyKey())
        proxyKey = SocketProxyKey()
        web = WebView2Engine(.init(data: support.appendingPathComponent("web", isDirectory: true), loader: places.program.appendingPathComponent("WebView2Loader.dll")), key: proxyKey,
                             schemes: [PluginPageServer.scheme, PlayerPages.scheme])
        #else
        web = NoWebEngine()
        #endif
    }

    /// Where a user of this system looks for downloads.
    private static var downloads: URL {
        (take(indium_downloads_folder()).map { URL(fileURLWithPath: $0, isDirectory: true) })
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    private nonisolated static func take(_ text: UnsafeMutablePointer<CChar>?) -> String? {
        guard let text else { return nil }
        defer { free(text) }
        return String(cString: text)
    }

    /// The app's language first, then all that the user reads.
    static func languages(_ places: Places) -> [String] {
        let user = take(indium_languages())?.split(separator: ",").map(String.init) ?? []
        let ours = (try? FileManager.default.contentsOfDirectory(atPath: places.resources.appendingPathComponent("Languages").path))?.sorted() ?? []
        let first = user.lazy.compactMap { LanguageTag.choose(for: [$0], source: nil, fallback: nil, translated: ours) }.first ?? "en"
        return [first] + user.filter { $0 != first }
    }

    // MARK: The system

    func open(_ url: URL) { _ = indium_open(url.isFileURL ? url.nativePath : url.absoluteString) }
    func copy(_ text: String, html: Bool) { _ = indium_copy(text, html ? text : nil) }
    func copy(_ url: URL) { copy(url.absoluteString, html: false) }

    /// Shows files where they are, picked.
    func reveal(_ files: [URL]) {
        for (_, files) in Dictionary(grouping: files, by: { $0.deletingLastPathComponent() }) {
            let paths = files.map { strdup($0.nativePath) }
            _ = paths.map { UnsafePointer($0) }.withUnsafeBufferPointer { indium_reveal($0.baseAddress, Int32($0.count)) }
            paths.forEach { free($0) }
        }
    }

    /// The system's window to pick files, or a folder. Empty: the user picked none.
    /// - Parameter endings: nil: a folder.
    func pick(_ endings: [String]?, from start: URL? = nil) async -> [URL] {
        let start = start?.nativePath, pattern = endings?.map { "*." + $0 }.joined(separator: ";")
        return await withCheckedContinuation { reply in
            let thread = Thread {
                reply.resume(returning: (Self.take(indium_pick(start, pattern)) ?? "").split(separator: "\n").map { URL(fileURLWithPath: String($0), isDirectory: endings == nil) })
            }
            thread.start()
        }
    }

    func copy(picked file: URL, to place: URL) async throws {
        try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: file, to: place) }.value
    }

    func mediaType(of ending: String) -> String? { Self.take(indium_media_type("." + ending)) }

    static func stayAwake(_ on: Bool) { indium_stay_awake(on) }

    /// What another start of the program was to open, and clicked notifications.
    static func listen() {
        indium_listen({ what in
            let what = what.map { String(cString: $0) } ?? ""
            Task { @MainActor in
                Bridge.shared.windows.showMain()
                if !what.isEmpty { Bridge.shared.open(what) }
            }
        }, { id in
            let id = id.flatMap { UUID(uuidString: String(cString: $0)) }
            Task { @MainActor in if let id { Bridge.shared.shell.showTask(id) } }
        })
    }
    static func notify(_ title: String, _ text: String, _ task: UUID) { indium_notify(title, text, task.uuidString) }
    /// - Parameter percent: nil: nothing runs.
    static func show(progress percent: Int?, waiting: Int) { indium_progress(percent.map(Int32.init) ?? -1, waiting > 0) }
    static func bringToFront(_ title: String) { indium_front(title) }
    nonisolated static func complain(_ text: String) {
        // Nobody closes a window while it is tested.
        if ProcessInfo.processInfo.environment["INDIUM_MAIN"] != nil { Kotlin.log(text) } else { indium_complain(text) }
    }

    private nonisolated(unsafe) static var woke: @Sendable () -> Void = {}
    static func onWake(_ woke: @escaping @Sendable () -> Void) {
        self.woke = woke
        indium_on_wake { DesktopPlatform.woke() }
    }

    // MARK: Pages

    var browserAgent: String { "" }
    #if HAS_WEB
    private let proxyKey: SocketProxyKey, proxyCredential = WebProxyCredential()

    func localProxy(_ handler: any WebProxyHandler, policy: @escaping @Sendable (Int) -> NetworkPolicy?) throws -> any LocalProxy {
        WebProxyServer(network: SocketProxyNetwork(key: proxyKey), credential: proxyCredential, handler: handler, gate: FirewallGate(policy: policy))
    }

    func facts(of certificate: Data) -> CertificateFacts {
        SocketCertificate(certificate).map { CertificateFacts(name: $0.name, isSelfSigned: $0.isSelfSigned, validUntil: $0.validUntil) } ?? CertificateFacts()
    }

    func fetch(_ job: ScriptFetch) async -> String {
        var fetcher = ScriptFetcher(job.request, url: job.url, policy: job.policy, network: job.network, pageHost: job.pageHost,
                                    cookies: job.request.anonymous == true ? [] : await job.profile.cookies(), events: job.events)
        switch job.route {
        case .direct: break
        case .proxy(.proxy(let port, let user, let password), _):
            fetcher.connection = ConnectionOptions(proxy: "http://\(user):\(password.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")@127.0.0.1:\(port)")
            fetcher.onlyKey = proxyKey.hash
        case .proxy, .unavailable: return #"{"error":"error","message":\#(JSHostValue.string(L("The local proxy isn't running. Try again later")).jsonString)}"#
        }
        let (answer, cookies) = await fetcher.run(curl)
        for cookie in cookies { await job.profile.setCookie(cookie) }
        return answer
    }
    #else
    func localProxy(_ handler: any WebProxyHandler, policy: @escaping @Sendable (Int) -> NetworkPolicy?) throws -> any LocalProxy { throw NoWebEngine.missing }
    func facts(of certificate: Data) -> CertificateFacts { CertificateFacts() }
    func fetch(_ job: ScriptFetch) async -> String { #"{"error":"not supported"}"# }
    #endif

    // MARK: Transfers and media

    /// Nothing stops it while the app is behind others.
    func files(_ store: TaskStore, _ layout: StorageLayout) -> any WebFileEngine { HTTPDownloadEngine(store: store, layout: layout, transport: curl) }

    func transfers(_ ledger: TransferLedger, _ layout: StorageLayout) -> any TransferService {
        let service = HTTPTransferService(ledger: ledger, transport: curl, stagingDir: layout.stagingDir)
        transferService = service
        Task { service.resumeUnfinished() }
        return service
    }

    #if HAS_WEB
    func makePlayer(_ model: AppModel) -> any FilePlaying {
        let film = FilmPage(web), player = FilePlayer(model, on: film)
        film.player = player
        self.film = film
        return player
    }
    /// What the screens show of the player.
    private(set) var film: FilmPage?
    #else
    func makePlayer(_ model: AppModel) -> any FilePlaying { SystemPlayer(model) }
    #endif
    #if canImport(DMMedia)
    func prepareLinux() { LinuxBackend.shared.setVideo(FFmpeg.videoDevices) }
    /// Before any plug-in runs. `crash`: how the app ended the last time.
    func guardVideo(after crash: CrashReport?) {
        FFmpeg.guardVideo(file: layout.supportRoot.appendingPathComponent("Log/video.txt"), about: "Indium \(BuildFlavor.versionText)", crashed: crash?.mayBeDriver == true)
    }
    #else
    func prepareLinux() {}
    func guardVideo(after crash: CrashReport?) {}
    #endif
    func socketsMayBeTakenBack() { CurlTransport.forgetConnections() }
}

/// Settings that are secrets, each a file that only this user can read on this computer.
final class ProtectedSecrets: SecretStore {
    private let folder: URL
    init(_ folder: URL) { self.folder = folder }

    /// Any text may be a key; not every text is a file's name.
    private func file(_ key: String) -> URL { folder.appendingPathComponent(Data(key.utf8).map { String(format: "%02x", $0) }.joined()) }

    private func protect(_ data: Data, decrypt: Bool) -> Data? {
        var size = 0
        guard let made = data.withUnsafeBytes({ indium_protect($0.baseAddress, $0.count, decrypt, &size) }) else { return nil }
        return Data(bytesNoCopy: made, count: size, deallocator: .free)
    }

    func secret(_ key: String) -> String? {
        Records.shared.data(file(key)).flatMap { protect($0, decrypt: true) }.flatMap { String(data: $0, encoding: .utf8) }
    }

    func setSecret(_ key: String, _ value: String?) {
        guard let value else { return Records.shared.remove(file(key)) }
        guard let data = protect(Data(value.utf8), decrypt: false) else { return }
        Records.shared.keep(data: data, in: file(key))
    }
}

#if !HAS_WEB
/// Films open in an app of the user's, once they are whole.
@MainActor
private final class SystemPlayer: FilePlaying {
    private unowned let model: AppModel
    init(_ model: AppModel) { self.model = model }

    let isOpen = false, keepsRunning = false
    func play(_ item: TaskFiles.Item, of owner: UUID) { if let file = model.place(of: item, in: owner) { model.platform.open(file) } }
    func close() {}
    func socketsMayBeTakenBack() {}
}
#endif
