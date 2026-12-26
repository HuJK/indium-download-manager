import DMApple
import DMCore
import DMCurl
import DMLinux
import DMMedia
import DMProxy
import DMRuntime
import DMSniff
import DMWasm
import DMWeb
import Foundation
import Security
import UniformTypeIdentifiers

/// The core's platform on Apple's systems. What the iPhone and the Mac do differently is in their `System` and `Screens`.
@MainActor
final class ApplePlatform: Platform {
    private static let id = Bundle.main.bundleIdentifier ?? "org.hujk.indium"

    let layout = System.layout
    let secrets: any SecretStore = KeychainSecrets(service: ApplePlatform.id + ".plugin-secrets")
    let web: any WebEngine
    let http: any HTTPTransport = FirewallTransport(URLSessionTransport.shared, byAddress: FirewallTunnelTransport())
    let curl: any HTTPTransport = CurlTransport.guarded(.init(systemProxy: { SystemProxy.address(for: $0) }))
    let media: any MediaCore = FFmpeg()
    let streamTools: any StreamMediaTools = AppleStreamTools(media: FFmpeg())
    let sockets: (any SocketCore)? = HostSockets()
    private let proxyKey = Result { try WebProxyKey() }
    private let proxyCredential = WebProxyCredential()
    private let reports = SystemReports()
    /// They go on while the app is not running, each in a session of its own.
    #if os(iOS)
    private weak var fileEngine: URLSessionEngine?
    private weak var transferService: BackgroundTransferService?
    #endif

    var systemName: String { System.name }
    var resources: URL? { Bundle.main.resourceURL }
    var browserAgent: String { System.browserAgent }

    #if STORE_BUILD
    /// The unlocks, through In-App Purchase.
    let purchases = Purchases()
    var allowance: Allowance { purchases.allowance }
    var allowanceChanged: @MainActor () -> Void = {} { didSet { purchases.onChange = allowanceChanged } }
    #else
    var allowance: Allowance { .unlimited }
    var allowanceChanged: @MainActor () -> Void = {}
    #endif

    init() {
        let engine = WebKitEngine()
        engine.hide = { Screens.park($0, size: $1) }
        web = engine
    }

    /// Once the model is there.
    func begin(_ model: AppModel) { reports.begin(model) }

    func appCameBack() {
        #if STORE_BUILD
        Task { await purchases.catchUp() }
        #endif
    }

    func open(_ url: URL) { System.open(url) }
    func copy(_ text: String, html: Bool) { System.copy(text, html: html) }
    func copy(_ url: URL) { System.copy(url) }

    func copy(picked file: URL, to place: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            var failure: NSError?, result = Result<Void, Error>.success(())
            NSFileCoordinator().coordinate(readingItemAt: file, error: &failure) { ready in
                result = Result { try FileManager.default.copyItem(at: ready, to: place) }
            }
            if let failure { throw failure }
            try result.get()
        }.value
    }

    func mediaType(of ending: String) -> String? { UTType(filenameExtension: ending)?.preferredMIMEType }

    func localProxy(_ handler: any WebProxyHandler, policy: @escaping @Sendable (Int) -> NetworkPolicy?) throws -> any LocalProxy {
        WebProxyServer(key: try proxyKey.get(), credential: proxyCredential, handler: handler, gate: FirewallGate(policy: policy))
    }

    func fetch(_ job: ScriptFetch) async -> String { await UserscriptFetch.perform(job) }

    func facts(of certificate: Data) -> CertificateFacts {
        guard let certificate = SecCertificateCreateWithData(nil, certificate as CFData) else { return CertificateFacts() }
        var facts = CertificateFacts(name: SecCertificateCopySubjectSummary(certificate) as String?)
        if let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate), let subject = SecCertificateCopyNormalizedSubjectSequence(certificate) {
            facts.isSelfSigned = issuer as Data == subject as Data
        }
        if #available(iOS 18.0, macOS 15.0, *) { facts.validUntil = SecCertificateCopyNotValidAfterDate(certificate) as Date? }
        return facts
    }

    // MARK: Transfers and media

    #if os(iOS)
    /// The system downloads, also while the app is suspended.
    func files(_ store: TaskStore, _ layout: StorageLayout) -> any WebFileEngine {
        let engine = URLSessionEngine(store: store, layout: layout, identifier: Self.id + ".downloads")
        engine.transport = curl
        fileEngine = engine
        return engine
    }

    func transfers(_ ledger: TransferLedger, _ layout: StorageLayout) -> any TransferService {
        let service = BackgroundTransferService(ledger: ledger, identifier: Self.id + ".transfers", stagingDir: layout.stagingDir)
        transferService = service
        return service
    }

    /// The system started the app because a session of its own has news; `done` is called when all of it was heard.
    func sessionHasNews(_ identifier: String, done: @escaping () -> Void) {
        switch identifier {
        case Self.id + ".downloads": fileEngine?.backgroundCompletionHandler = done
        case Self.id + ".transfers": transferService?.backgroundCompletionHandler = done
        default: done()
        }
    }
    #else
    /// The app downloads by itself. A session in the background goes on without it, and the Mac's system puts such downloads
    /// off, for minutes, whenever the app is behind others and there is much to do.
    func files(_ store: TaskStore, _ layout: StorageLayout) -> any WebFileEngine {
        let web = URLSessionTransport(holds: true) { configuration in
            // Without a network it waits for one.
            configuration.waitsForConnectivity = true
        }
        return HTTPDownloadEngine(store: store, layout: layout, transport: FirewallTransport(web, byAddress: FirewallTunnelTransport()))
    }

    func transfers(_ ledger: TransferLedger, _ layout: StorageLayout) -> any TransferService {
        let service = HTTPTransferService(ledger: ledger, transport: curl, stagingDir: layout.stagingDir)
        Task { service.resumeUnfinished() }
        return service
    }
    #endif

    func makePlayer(_ model: AppModel) -> any FilePlaying { FilePlayer(model) }

    func prepareLinux() { LinuxBackend.shared.setVideo(FFmpeg.videoDevices) }

    func socketsMayBeTakenBack() {
        FFmpeg.socketsMayBeTakenBack()
        CurlTransport.forgetConnections()
    }
}

extension AppModel {
    /// The app has one, made before its first window.
    static let shared: AppModel = {
        let platform = ApplePlatform(), model = AppModel(platform)
        platform.begin(model)
        return model
    }()

    var apple: ApplePlatform { platform as! ApplePlatform }
    #if STORE_BUILD
    var purchases: Purchases { apple.purchases }
    #endif
}
