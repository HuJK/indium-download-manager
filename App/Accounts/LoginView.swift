import SwiftUI
import WebKit
import DMApple
import DMCore

/// The app's login window (plan section 1.7): the address and lock are drawn by the app, the page is
/// the real site, in the plugin's own website data. It closes by itself once the cookie the plugin
/// declared (`doneWhenCookie`) appears or changes. No plugin script runs here: the user types passwords.
struct LoginView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: LoginRequest
    @State private var session: LoginSession?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let session {
                    addressBar(session)
                    if session.isLoading {
                        ProgressView(value: session.progress).progressViewStyle(.linear)
                    } else {
                        Divider()
                    }
                    if let page = session.pages.last {
                        LoginWebView(webView: page).id(ObjectIdentifier(page))
                    }
                } else {
                    Spacer()
                }
            }
            .navigationTitle(request.account.title.map { "Sign In to \($0)" } ?? "Sign In to \"\(request.plugin.manifest.name)\"")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { close() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { Task { await finishByHand() } }
                }
            }
        }
        .task {
            guard session == nil else { return }
            let session = LoginSession(account: request.account, store: model.dataStore(for: request.plugin.id),
                                       jar: model.pluginCookieJar(for: request.plugin.id))
            session.onSignedIn = { succeed(known: true) }
            self.session = session
            await session.start()
        }
        .interactiveDismissDisabled(session?.pages.count ?? 0 > 1)
    }

    private func addressBar(_ session: LoginSession) -> some View {
        HStack(spacing: 6) {
            Image(systemName: session.isSecure ? "lock.fill" : "exclamationmark.triangle")
                .foregroundStyle(session.isSecure ? Color.secondary : Color.orange)
            Text(session.url?.host ?? "")
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if session.pages.count > 1 {
                Button("Close Window") { session.closeTop() }.font(.callout)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
    }

    /// The user pressed "Done": signed in if the cookie is there (or the plugin declared none to watch).
    private func finishByHand() async {
        guard let session else { return close() }
        switch await session.check() {
        case true?: succeed(known: true)
        case nil: succeed(known: false)
        case false?: close()
        }
    }

    private func succeed(known: Bool) {
        session?.stop()
        model.accountSignedIn(request.plugin, request.account, known: known)
        request.onSignedIn?()
        dismiss()
    }

    private func close() {
        session?.stop()
        Task { await model.refreshAccounts(request.plugin) }
        dismiss()
    }
}

/// The pages of one login: the site, and the windows it opens on top (sign in with another
/// account's popup keeps `window.opener`).
@MainActor
@Observable
final class LoginSession: NSObject {
    let account: PluginAccount
    let store: WKWebsiteDataStore
    /// The plugin's cookies: WebKit's and those the proxy keeps (an HttpOnly done cookie is there).
    let jar: PluginCookieJar
    @ObservationIgnored private var vaultObserver: UUID?
    private(set) var pages: [WKWebView] = []
    private(set) var url: URL?
    private(set) var isLoading = false
    private(set) var progress = 0.0
    var isSecure: Bool { url?.scheme?.lowercased() == "https" }
    var onSignedIn: (@MainActor () -> Void)?
    /// The done cookie's value when the window opened: signing in again must change it.
    private var initialValue: String?
    private var finished = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    init(account: PluginAccount, store: WKWebsiteDataStore, jar: PluginCookieJar) {
        self.account = account
        self.store = store
        self.jar = jar
    }

    func start() async {
        initialValue = account.doneCookieValue(cookies: await jar.allCookies())
        store.httpCookieStore.add(self)
        vaultObserver = jar.vault?.observe { [weak self] in
            Task { @MainActor in await self?.cookiesChanged() }
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.applicationNameForUserAgent = RichBrowser.safariUserAgentSuffix
        let page = WKWebView(frame: .zero, configuration: config)
        push(page)
        let start = account.start.flatMap(URL.init(string:)) ?? account.siteHost.flatMap { URL(string: "https://\($0)/") }
        if let start { page.load(URLRequest(url: start)) }
    }

    /// Whether the account is signed in now; nil when the plugin declared no cookie to watch.
    func check() async -> Bool? {
        account.isSignedIn(cookies: await jar.allCookies())
    }

    func stop() {
        finished = true
        store.httpCookieStore.remove(self)
        if let vaultObserver { jar.vault?.stopObserving(vaultObserver) }
        vaultObserver = nil
        observations = []
        for page in pages {
            page.stopLoading()
            page.navigationDelegate = nil
            page.uiDelegate = nil
        }
    }

    func closeTop() {
        guard pages.count > 1 else { return }
        pages.removeLast().stopLoading()
        observeTop()
    }

    private func push(_ page: WKWebView) {
        page.navigationDelegate = self
        page.uiDelegate = self
        #if DEBUG
        page.isInspectable = true
        #endif
        pages.append(page)
        observeTop()
    }

    private func observeTop() {
        guard let page = pages.last else { return }
        url = page.url
        isLoading = page.isLoading
        progress = page.estimatedProgress
        observations = [
            page.observe(\.url) { [weak self] wv, _ in MainActor.assumeIsolated { self?.url = wv.url } },
            page.observe(\.isLoading) { [weak self] wv, _ in MainActor.assumeIsolated { self?.isLoading = wv.isLoading } },
            page.observe(\.estimatedProgress) { [weak self] wv, _ in MainActor.assumeIsolated { self?.progress = wv.estimatedProgress } },
        ]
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

extension LoginSession: WKHTTPCookieStoreObserver {
    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor in await self.cookiesChanged() }
    }
}

extension LoginSession: WKNavigationDelegate, WKUIDelegate {
    /// The plugin's data store may be behind the local proxy, which signs each host with its own leaf.
    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if let credential = await AppModel.shared.webProxy.credential(for: challenge) { return (.useCredential, credential) }
        return (.performDefaultHandling, nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        // Sign-in pages go through other sites (single sign-on); only odd schemes are kept out.
        let allowed = ["http", "https", "about", "blob", "data", "javascript"].contains(scheme)
        if navigationAction.shouldPerformDownload { return (.cancel, preferences) }
        return (allowed ? .allowHere : .cancel, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        // Nothing is downloaded from the login window.
        navigationResponse.canShowMIMEType ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let page = WKWebView(frame: .zero, configuration: configuration)
        push(page)
        return page
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let i = pages.firstIndex(of: webView), i > 0 else { return }
        pages.remove(at: i)
        observeTop()
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        _ = await present(message, host: frame.request.url?.host, confirm: false)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await present(message, host: frame.request.url?.host, confirm: true)
    }

    private func present(_ message: String, host: String?, confirm: Bool) async -> Bool {
        guard let top = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else { return false }
        var presenter = top
        while let next = presenter.presentedViewController { presenter = next }
        return await withCheckedContinuation { done in
            let alert = UIAlertController(title: host, message: message, preferredStyle: .alert)
            if confirm { alert.addAction(UIAlertAction(title: L("Cancel"), style: .cancel) { _ in done.resume(returning: false) }) }
            alert.addAction(UIAlertAction(title: L("OK"), style: .default) { _ in done.resume(returning: true) })
            presenter.present(alert, animated: true)
        }
    }
}

private struct LoginWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {}
}
