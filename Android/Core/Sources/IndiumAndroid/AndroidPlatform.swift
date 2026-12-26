import CryptoExtras
import Crypto
import DMCore
import DMCurl
import DMLinux
import DMMedia
import DMRuntime
import DMSniff
import DMWasm
import DMWeb
import Foundation
import SocketProxy
import TorrentKit

/// The core's platform on Android. What only Java can ask of the system is done in Kotlin (`System.kt`).
@MainActor
final class AndroidPlatform: Platform {
    /// Where things are, from Kotlin.
    struct Places: Decodable {
        var system: String
        /// The app's files, unpacked (`Bundle.app`).
        var resources: String
        /// Only the app's.
        var support: String
        /// The downloads: the Files app shows them (`DownloadsProvider`).
        var downloads: String
        /// The certificates the system trusts (PEM).
        var certificates: String
        /// Which of the languages the app has.
        var language: String
    }

    let systemName: String
    let resources: URL?
    let layout: StorageLayout
    let secrets: any SecretStore = KeystoreSecrets()
    var allowance: Allowance { .unlimited }
    var allowanceChanged: @MainActor () -> Void = {}

    let webViews = WebViewEngine()
    var web: any WebEngine { webViews }
    let curl: any HTTPTransport
    /// Android has no HTTP of its own that keeps to the app's rules.
    var http: any HTTPTransport { curl }
    let sockets: (any SocketCore)? = nil
    let media: any MediaCore = FFmpeg()
    let streamTools: any StreamMediaTools = StreamTools()

    init(_ places: Places) {
        systemName = places.system
        resources = URL(fileURLWithPath: places.resources, isDirectory: true)
        layout = StorageLayout(downloadsRoot: URL(fileURLWithPath: places.downloads, isDirectory: true),
                               supportRoot: URL(fileURLWithPath: places.support, isDirectory: true))
        TorrentSettings.ownCACertificates = URL(fileURLWithPath: places.certificates)
        var options = CurlTransport.Options(caBundle: places.certificates)
        options.systemProxy = { Kotlin.ask("proxy", ["url": .string($0.absoluteString)])?.stringValue }
        curl = CurlTransport.guarded(options)
        PlayerNetwork.sockets = webViews.network
        // Android lets an app make code while it runs.
        WasmEngine.translate()
    }

    func open(_ url: URL) { Kotlin.ask("open", ["url": .string(url.absoluteString)]) }
    func copy(_ text: String, html: Bool) { Kotlin.ask("copy", ["text": .string(text), "html": .bool(html)]) }
    func copy(_ url: URL) { copy(url.absoluteString, html: false) }

    /// What the user picked is in the app's own space already (`MainActivity`): another app's file has no path here.
    func copy(picked file: URL, to place: URL) async throws {
        try await Task.detached(priority: .userInitiated) { try FileManager.default.moveItem(at: file, to: place) }.value
    }

    func mediaType(of ending: String) -> String? { Kotlin.ask("mediaType", ["ending": .string(ending)])?.stringValue }

    // MARK: Pages

    var browserAgent: String { "" }

    func localProxy(_ handler: any WebProxyHandler, policy: @escaping @Sendable (Int) -> NetworkPolicy?) throws -> any LocalProxy {
        let proxy = WebProxyServer(network: webViews.network, credential: proxyCredential, handler: handler, gate: FirewallGate(policy: policy))
        proxy.cameToNothing = { [webViews, proxyCredential] request, code in
            Task { @MainActor in webViews.nothingCame(request, code, user: proxyCredential.user(uid: request.uid)) }
        }
        return proxy
    }
    /// The same after a restart of the proxy: the profiles know it.
    private let proxyCredential = WebProxyCredential()

    func fetch(_ job: ScriptFetch) async -> String {
        var fetcher = ScriptFetcher(job.request, url: job.url, policy: job.policy, network: job.network, pageHost: job.pageHost,
                                    cookies: job.request.anonymous == true ? [] : await job.profile.cookies(), events: job.events)
        switch job.route {
        case .direct: break
        case .proxy(.proxy(let port, let user, let password), _):
            fetcher.connection = ConnectionOptions(proxy: "http://\(user):\(password.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")@127.0.0.1:\(port)")
            fetcher.onlyKey = webViews.key.hash
        case .proxy, .unavailable: return #"{"error":"error","message":\#(JSHostValue.string(L("The local proxy isn't running. Try again later")).jsonString)}"#
        }
        let (answer, cookies) = await fetcher.run(curl)
        for cookie in cookies { await job.profile.setCookie(cookie) }
        return answer
    }

    func facts(of certificate: Data) -> CertificateFacts {
        guard let facts = Kotlin.ask("web/facts", ["certificate": .string(certificate.base64EncodedString())]) else { return CertificateFacts() }
        return CertificateFacts(name: facts["name"]?.stringValue, isSelfSigned: facts["selfSigned"]?.boolValue == true,
                                validUntil: facts["until"]?.numberValue.map(Date.init(timeIntervalSince1970:)))
    }

    // MARK: Transfers and media

    /// It goes on while the app is away: `Background` keeps the process.
    func files(_ store: TaskStore, _ layout: StorageLayout) -> any WebFileEngine { HTTPDownloadEngine(store: store, layout: layout, transport: curl) }

    func transfers(_ ledger: TransferLedger, _ layout: StorageLayout) -> any TransferService {
        let service = HTTPTransferService(ledger: ledger, transport: curl, stagingDir: layout.stagingDir)
        Task { service.resumeUnfinished() }
        return service
    }

    func makePlayer(_ model: AppModel) -> any FilePlaying { FilePlayer(model) }
    func prepareLinux() { LinuxBackend.shared.setVideo(FFmpeg.videoDevices) }
    /// Android takes no socket back: only the network may have become another one.
    func socketsMayBeTakenBack() { CurlTransport.forgetConnections() }
}

/// Settings that are secrets, encrypted with a key of the system's (`Secrets.kt`).
final class KeystoreSecrets: SecretStore {
    func secret(_ key: String) -> String? { Kotlin.ask("secret", ["key": .string(key)])?.stringValue }
    func setSecret(_ key: String, _ value: String?) { Kotlin.ask("setSecret", ["key": .string(key), "value": value.map(JSONValue.string) ?? .null]) }
}

private struct StreamTools: StreamMediaTools {
    func decryptAES128CBC(_ data: Data, key: Data, iv: Data) throws -> Data {
        try AES._CBC.decrypt(data, using: SymmetricKey(data: key), iv: AES._CBC.IV(ivBytes: iv))
    }
    func fragment(_ input: URL, to output: URL) async throws { try await FFmpeg().fragment(input, to: output) }
}
