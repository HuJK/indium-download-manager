#if !STORE_BUILD
import Foundation
import Observation
import DMCore
import DMMarket

/// A side-loaded userscript waiting for the user's yes (`UserscriptInstallView`): its folder, ready
/// to install, with its files fetched and checked once.
struct UserscriptInstallRequest: Identifiable {
    let id = UUID()
    let stage: URL
    let prepared: UserscriptSideload.Prepared
    /// The installed script this one replaces (an update, or the same script again).
    let replacing: InstalledPlugin?
    /// What it asks for beyond what the user agreed to for `replacing`.
    let changes: [String]
    let origin: URL?
    var manifest: PluginManifest { prepared.manifest }
}

/// The full build's side-loading of userscripts (plan section 14, 油猴腳本的相容): a `.user.js` file,
/// a `.user.js` link a browser opened, or a newer version of an installed one. Every script goes in
/// the `local` namespace, unreviewed, and only after the user has seen what it does; an update whose
/// permissions did not grow replaces the old version without asking (Tampermonkey asks for neither).
@MainActor
@Observable
final class UserscriptInstaller {
    @ObservationIgnored weak var model: AppModel?
    /// Scripts whose update is being looked for.
    private(set) var checking: Set<String> = []
    /// What the last look found, by script (shown where the user asked: its settings).
    private(set) var results: [String: String] = [:]
    /// Newer versions that ask for more, waiting for the user in the script's settings.
    private(set) var pending: [String: UserscriptInstallRequest] = [:]
    @ObservationIgnored private var offering = false

    static let namespace = OfficialSource.unsigned.id

    /// Scripts come from the 「未簽名插件」 source; without it nothing is installed or updated from files.
    private func isAllowed() -> Bool {
        guard let model, !model.markets.allowsUnsigned else { return true }
        model.showBanner("沒有開「未簽名插件」，不能安裝。到「設定 → 更新源」打開")
        return false
    }

    /// A `.user.js` a browser was about to open.
    func offer(_ url: URL) {
        guard !offering, model?.userscriptInstall == nil, isAllowed() else { return }
        offering = true
        model?.showBanner("正在讀取腳本…")
        Task {
            defer { offering = false }
            do {
                let (stage, prepared) = try await Self.background {
                    let data = try LimitedFetch.get(url, limit: UserscriptSideload.maxScriptBytes)
                    return try Self.prepare(String(decoding: data, as: UTF8.self), fileName: url.lastPathComponent, origin: url)
                }
                present(stage, prepared, origin: url)
            } catch {
                model?.showBanner("無法安裝腳本：\(error.localizedDescription)")
            }
        }
    }

    /// A `.user.js` file the user picked.
    func offer(source: String, fileName: String) {
        guard isAllowed() else { return }
        Task {
            do {
                let (stage, prepared) = try await Self.background { try Self.prepare(source, fileName: fileName, origin: nil) }
                present(stage, prepared, origin: nil)
            } catch {
                model?.showBanner("無法安裝腳本：\(error.localizedDescription)")
            }
        }
    }

    private func present(_ stage: URL, _ prepared: UserscriptSideload.Prepared, origin: URL?) {
        guard let model else { return }
        let replacing = model.plugins.plugin(Self.namespace + "/" + prepared.manifest.id)
        let changes = replacing.map { UserscriptSideload.changes(from: $0.manifest, to: prepared.manifest) } ?? []
        model.userscriptInstall = UserscriptInstallRequest(stage: stage, prepared: prepared, replacing: replacing,
                                                           changes: changes, origin: origin)
    }

    func confirm(_ request: UserscriptInstallRequest) {
        defer { discard(request) }
        install(request.stage, updating: request.replacing != nil)
    }

    /// A screen showing `request` went away. The folder stays while the request is still waiting:
    /// the sheet moves to whichever screen is in front (`RootView`), and a reviewed update stays
    /// in the script's settings until the next check.
    func released(_ request: UserscriptInstallRequest) {
        guard model?.userscriptInstall?.id != request.id, !pending.values.contains(where: { $0.id == request.id }) else { return }
        discard(request)
    }

    /// The folder goes (after installing, or when the user said no).
    func discard(_ request: UserscriptInstallRequest) {
        try? FileManager.default.removeItem(at: request.stage)
        if let id = request.replacing?.id, pending[id]?.id == request.id { pending[id] = nil }
    }

    private func install(_ stage: URL, updating: Bool) {
        guard let model else { return }
        do {
            let plugin = try model.plugins.install(from: stage, namespace: Self.namespace)
            let text = updating ? "已更新到 \(plugin.manifest.version)" : "已安裝（未經審核）"
            results[plugin.id] = text
            model.showBanner(updating ? "已更新「\(plugin.manifest.name)」到 \(plugin.manifest.version)" : text + "：\(plugin.manifest.name)")
        } catch {
            model.showBanner("安裝失敗：\(error.localizedDescription)")
        }
    }

    private func report(_ text: String, for plugin: InstalledPlugin) {
        results[plugin.id] = text
        model?.showBanner("「\(plugin.manifest.name)」" + text)
    }

    // MARK: Updates

    /// Where an installed side-loaded script looks for updates; nil: it cannot.
    static func updateURLs(of plugin: InstalledPlugin) -> (check: URL, download: URL)? {
        guard plugin.namespace == namespace, let meta = metadata(of: plugin) else { return nil }
        return UserscriptSideload.updateURLs(meta, origin: .read(in: plugin.directory))
    }

    private static func metadata(of plugin: InstalledPlugin) -> UserscriptMetadata? {
        guard let file = UserscriptConversion.scriptFile(in: plugin.directory),
              let source = try? String(contentsOf: plugin.directory.appendingPathComponent(file), encoding: .utf8) else { return nil }
        return UserscriptMetadata.parse(source)
    }

    /// Looks for a newer version. Same permissions: it replaces the old one. More: the user decides.
    func checkUpdate(_ plugin: InstalledPlugin) {
        guard let urls = Self.updateURLs(of: plugin), !checking.contains(plugin.id), isAllowed() else { return }
        if let old = pending.removeValue(forKey: plugin.id) { try? FileManager.default.removeItem(at: old.stage) }
        results[plugin.id] = nil
        checking.insert(plugin.id)
        let local = plugin.manifest.version
        let origin = UserscriptSideload.Origin.read(in: plugin.directory)?.url.flatMap(URL.init(string:))
        Task {
            defer { checking.remove(plugin.id) }
            do {
                let found = try await Self.background { () -> (URL, UserscriptSideload.Prepared)? in
                    let check = String(decoding: try LimitedFetch.get(urls.check, limit: UserscriptSideload.maxScriptBytes), as: UTF8.self)
                    guard let remote = UserscriptMetadata.parse(check)?.first("version"),
                          UserscriptSideload.isNewer(remote, than: local) else { return nil }
                    let source = urls.check == urls.download ? check
                        : String(decoding: try LimitedFetch.get(urls.download, limit: UserscriptSideload.maxScriptBytes), as: UTF8.self)
                    return try Self.prepare(source, fileName: urls.download.lastPathComponent, origin: origin)
                }
                guard let (stage, prepared) = found else { return report("已是最新版（\(local)）", for: plugin) }
                guard prepared.manifest.id == plugin.manifest.id else {
                    try? FileManager.default.removeItem(at: stage)
                    return report("的新版改了名稱或命名空間，請重新安裝", for: plugin)
                }
                let changes = UserscriptSideload.changes(from: plugin.manifest, to: prepared.manifest)
                if changes.isEmpty {
                    defer { try? FileManager.default.removeItem(at: stage) }
                    install(stage, updating: true)
                } else {
                    // The user decides in the script's settings, where they asked.
                    pending[plugin.id] = UserscriptInstallRequest(stage: stage, prepared: prepared, replacing: plugin,
                                                                  changes: changes, origin: origin)
                    report("有新版 \(prepared.manifest.version)，多要了權限，請先看過", for: plugin)
                }
            } catch {
                report("檢查更新失敗：\(error.localizedDescription)", for: plugin)
            }
        }
    }

    // MARK: Off the main thread

    private nonisolated static func prepare(_ source: String, fileName: String, origin: URL?) throws -> (URL, UserscriptSideload.Prepared) {
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent("userscript-\(UUID().uuidString)")
        do {
            return (stage, try UserscriptSideload.prepare(source: source, fileName: fileName, origin: origin, stage: stage,
                                                          fetch: LimitedFetch.get))
        } catch {
            try? FileManager.default.removeItem(at: stage)
            throw error
        }
    }

    /// Runs blocking work (the fetches wait for the network) on a queue of its own, not Swift's pool.
    private nonisolated static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }
}

/// One GET, no cookies, at most `limit` bytes: what side-loading fetches (`UserscriptPacker.Fetch`).
final class LimitedFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let url: URL
    private var data = Data()
    private var failure: (any Error)?
    private let done = DispatchSemaphore(value: 0)

    private init(url: URL, limit: Int) {
        self.url = url
        self.limit = limit
    }

    static func get(_ url: URL, limit: Int) throws -> Data {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw URLError(.unsupportedURL) }
        let fetch = LimitedFetch(url: url, limit: limit)
        let session = URLSession(configuration: .ephemeral, delegate: fetch, delegateQueue: nil)
        session.dataTask(with: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)).resume()
        fetch.done.wait()
        session.invalidateAndCancel()
        if let failure = fetch.failure { throw failure }
        return fetch.data
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            failure = UserFacingError("\(url.host ?? url.absoluteString) 回應 \(http.statusCode)")
            return completionHandler(.cancel)
        }
        if response.expectedContentLength > Int64(limit) {
            failure = UserscriptPackError.tooLarge(url: url.absoluteString, limit: limit)
            return completionHandler(.cancel)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        self.data.append(data)
        if self.data.count > limit {
            failure = UserscriptPackError.tooLarge(url: url.absoluteString, limit: limit)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if failure == nil, let error { failure = error }
        done.signal()
    }
}
#endif
