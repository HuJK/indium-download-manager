import DMCore
import DMWeb
import Foundation
import Observation

/// The pages of one login: the site, and the windows it opens on top (sign in with another
/// account's popup keeps `window.opener`).
@MainActor
@Observable
final class LoginSession {
    let account: PluginAccount
    private let engine: any WebEngine
    private let profile: any WebProfile
    @ObservationIgnored private weak var model: AppModel?
    /// The plugin's cookies: the engine's and those the proxy keeps (an HttpOnly done cookie is there).
    let jar: PluginCookieJar
    @ObservationIgnored private var vaultObserver: UUID?
    @ObservationIgnored private var cookieObserver: UUID?
    private(set) var pages: [any BrowserPage] = []
    private(set) var url: URL?
    private(set) var isLoading = false
    private(set) var progress = 0.0
    var isSecure: Bool { url?.scheme?.lowercased() == "https" }
    var onSignedIn: (@MainActor () -> Void)?
    /// The done cookie's value when the window opened: signing in again must change it.
    private var initialValue: String?
    private var finished = false

    init(_ model: AppModel, _ request: LoginRequest) {
        (self.model, account, engine) = (model, request.account, model.web)
        (profile, jar) = (model.webProfile(for: request.plugin.id), model.pluginCookieJar(for: request.plugin.id))
    }

    func start() async {
        initialValue = account.doneCookieValue(cookies: await jar.allCookies())
        cookieObserver = profile.observeCookies { [weak self] in Task { await self?.cookiesChanged() } }
        vaultObserver = jar.vault?.observe { [weak self] in
            Task { @MainActor in await self?.cookiesChanged() }
        }
        var options = BrowserPageOptions(agentSuffix: model?.platform.browserAgent)
        #if DEBUG
        options.isInspectable = true
        #endif
        let page = engine.makePage(profile, options)
        push(page)
        let start = account.start.flatMap(URL.init(string:)) ?? account.siteHost.flatMap { URL(string: "https://\($0)/") }
        if let start { page.load(start) }
    }

    /// Whether the account is signed in now; nil when the plugin declared no cookie to watch.
    func check() async -> Bool? {
        account.isSignedIn(cookies: await jar.allCookies())
    }

    func stop() {
        finished = true
        if let cookieObserver { profile.stopObserving(cookieObserver) }
        cookieObserver = nil
        if let vaultObserver { jar.vault?.stopObserving(vaultObserver) }
        vaultObserver = nil
        for page in pages { page.close() }
    }

    func closeTop() {
        guard pages.count > 1 else { return }
        pages.removeLast().close()
        observeTop()
    }

    private func push(_ page: any BrowserPage) {
        page.delegate = self
        pages.append(page)
        observeTop()
    }

    private func observeTop() {
        guard let page = pages.last else { return }
        (url, isLoading, progress) = (page.url, page.isLoading, page.progress)
    }

    private func cookiesChanged() async {
        guard !finished else { return }
        let value = account.doneCookieValue(cookies: await jar.allCookies())
        guard let value, value != initialValue, !finished else { return }
        finished = true
        // Let the site finish the redirect that set the cookie before the window goes.
        try? await Task.sleep(nanoseconds: 600_000_000)
        onSignedIn?()
    }
}

extension LoginSession: BrowserPageDelegate {
    func page(_ page: any BrowserPage, changed: PageChange) { if page === pages.last { observeTop() } }

    /// The plugin's pages may be behind the local proxy, which signs each host with its own leaf.
    func page(_ page: any BrowserPage, trusts certificate: WebCertificate) -> Bool? { model?.webProxy.trusts(certificate) }

    func page(_ page: any BrowserPage, decide navigation: WebNavigation) async -> WebNavigationAnswer {
        // Sign-in pages go through other sites (single sign-on); only odd schemes are kept out. Nothing is downloaded.
        let scheme = navigation.request.url?.scheme?.lowercased() ?? ""
        return !navigation.isDownload && ["http", "https", "about", "blob", "data", "javascript"].contains(scheme) ? .allowHere : .cancel
    }

    func page(_ page: any BrowserPage, opens navigation: WebNavigation, make: @MainActor () -> any BrowserPage) -> (any BrowserPage)? {
        let made = make()
        push(made)
        return made
    }

    func pageClosed(_ page: any BrowserPage) {
        guard let i = pages.firstIndex(where: { $0 === page }), i > 0 else { return }
        pages.remove(at: i)
        observeTop()
    }

    func page(_ page: any BrowserPage, says message: String, asks: Bool, in frame: PageFrame) async -> Bool {
        await model?.shell.ask(message, title: frame.url?.host, buttons: (asks ? [(L("Cancel"), false)] : []) + [(L("OK"), true)], over: page) ?? false
    }
}
