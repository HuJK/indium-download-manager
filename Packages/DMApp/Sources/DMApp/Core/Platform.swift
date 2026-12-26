import DMCore
import DMRuntime
import DMSniff
import DMWeb
import Foundation

/// What the core needs of a platform, besides its windows (`Shell`). What is asked is the same everywhere, in the words of
/// Apple's systems, which came first; how it is done is the platform's. Only values and the ports of DMKit go through here.
@MainActor
protocol Platform: AnyObject {
    // MARK: The app on this system

    /// The system and its version, for what is written down when the app fails.
    var systemName: String { get }
    /// The folder of what comes with the app (`BuiltinPlugins`, `PreinstalledPlugins`).
    var resources: URL? { get }
    /// Where the app keeps things, and where downloads go.
    var layout: StorageLayout { get }
    var secrets: any SecretStore { get }
    /// How much this edition lets the user download.
    var allowance: Allowance { get }
    /// Called when that changes.
    var allowanceChanged: @MainActor () -> Void { get set }

    /// Opens an address with whatever the system has for it.
    func open(_ url: URL)
    func copy(_ text: String, html: Bool)
    func copy(_ url: URL)
    /// Copies a file the user picked. Another app may be writing it, or it is not on the device yet.
    func copy(picked file: URL, to place: URL) async throws
    /// The media type of a file name's ending.
    func mediaType(of ending: String) -> String?

    // MARK: Pages

    var web: any WebEngine { get }
    /// What pages see behind the engine's own name: that of the browser people know on this system, so that sites
    /// (Google's sign-in in particular) do not turn an "embedded" one away.
    var browserAgent: String { get }
    /// Makes the local proxy of web pages; it does not run yet.
    /// - Parameter policy: the rules of a client of the proxy besides the app's own.
    func localProxy(_ handler: any WebProxyHandler, policy: @escaping @Sendable (Int) -> NetworkPolicy?) throws -> any LocalProxy
    /// A script's `GM_xmlhttpRequest`; the answer as JSON text (`UserscriptHub`).
    func fetch(_ job: ScriptFetch) async -> String
    func facts(of certificate: Data) -> CertificateFacts

    // MARK: Transfers and media

    /// The system's HTTP.
    var http: any HTTPTransport { get }
    /// HTTP with a proxy of its own, a browser's fingerprint or any certificate.
    var curl: any HTTPTransport { get }
    /// Makes sockets for programs in JavaScript (`indium.net`); nil: they have none here.
    var sockets: (any SocketCore)? { get }
    func files(_ store: TaskStore, _ layout: StorageLayout) -> any WebFileEngine
    func transfers(_ ledger: TransferLedger, _ layout: StorageLayout) -> any TransferService
    var media: any MediaCore { get }
    var streamTools: any StreamMediaTools { get }
    func makePlayer(_ model: AppModel) -> any FilePlaying
    /// Before Linux starts: what its devices are made of.
    func prepareLinux()
    /// The system may have taken the sockets of the libraries back while the app was stopped.
    func socketsMayBeTakenBack()
}

/// A request a script makes through the app: with the cookies of the browser it runs in (unless `anonymous`), redirected only
/// to hosts the script may reach; the cookies a site sets go back to that browser.
struct ScriptFetch {
    var request: UserscriptRequest
    var url: URL
    var profile: any WebProfile
    var route: WebProxyService.Route
    var policy: NetworkPolicy
    /// The hosts the script may reach (`@connect`).
    var network: [HostPattern]
    var pageHost: String?
    /// The head and the progress while it comes; for a stream the body too, in pieces, and its end.
    var events: (@MainActor ([String: Any]) -> Void)?
}

/// What a certificate says of itself.
struct CertificateFacts {
    var name: String?
    var isSelfSigned = false
    var validUntil: Date?
}

/// The player of a task's files, also while they download.
@MainActor
protocol FilePlaying: AnyObject {
    /// From the tap on Play until it is closed.
    var isOpen: Bool { get }
    /// Something plays: the app runs on in the background, and so do the engines that need that.
    var keepsRunning: Bool { get }
    func play(_ item: TaskFiles.Item, of owner: UUID)
    func close()
    func socketsMayBeTakenBack()
}

/// The texts that come with the core.
enum CoreText {
    static func script(_ name: String) -> String {
        var url = Bundle.app.url(forResource: name, withExtension: "js")
        #if SWIFT_PACKAGE
        url = url ?? Bundle.module.url(forResource: name, withExtension: "js")
        #endif
        return url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }
}
