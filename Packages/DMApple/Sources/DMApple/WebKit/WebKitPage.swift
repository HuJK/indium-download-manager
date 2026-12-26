import DMCore
import DMRuntime
import DMWeb
import Foundation
import WebKit

/// The web view of a page.
public final class PageView: WKWebView {
    fileprivate(set) weak var page: WebKitPage?

    #if os(macOS)
    // WebKit tells an app on the Mac that a menu opens, but not for what. A script in the page says which link the pointer is
    // on, just before: its message comes over the same way as the menu, so it is here first.
    static let world = WKContentWorld.world(name: "indium-links")
    static let link = "indiumLink"
    static let script = WKUserScript(source: """
    window.addEventListener('contextmenu', (event) => {
      const link = event.composedPath().find((node) => node.localName === 'a' && node.href);
      window.webkit.messageHandlers.\(link).postMessage(link ? String(link.href) : '');
    }, true);
    """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)

    fileprivate var pointedAt: URL?

    public override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        defer { pointedAt = nil }
        guard let pointedAt, let page, let entries = page.delegate?.page(page, menuFor: pointedAt), !entries.isEmpty else { return }
        // The system's own, which open and save past the app.
        let theirs = ["OpenLink", "OpenLinkInNewWindow", "DownloadLinkedFile", "CopyLink", "DownloadImage", "DownloadMedia", "OpenImageInNewWindow", "OpenMediaInNewWindow"]
        menu.items.removeAll { item in theirs.contains { item.identifier?.rawValue == "WKMenuItemIdentifier" + $0 } }
        if let first = menu.items.first, !first.isSeparatorItem { menu.insertItem(.separator(), at: 0) }
        for (index, entry) in entries.enumerated() { menu.insertItem(EntryItem(entry), at: index) }
    }

    private final class EntryItem: NSMenuItem {
        private let run: @MainActor () -> Void

        init(_ entry: WebMenuItem) {
            run = entry.run
            super.init(title: entry.title, action: #selector(chosen), keyEquivalent: "")
            target = self
            image = NSImage(systemSymbolName: entry.symbol, accessibilityDescription: nil)
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError("not used") }

        @objc private func chosen() { MainActor.assumeIsolated { run() } }
    }
    #endif
}

#if os(macOS)
final class LinkEar: NSObject, WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard let text = message.body as? String, text.utf8.count < 1 << 20 else { return }
            (message.webView as? PageView)?.pointedAt = URL(string: text)
        }
    }
}
#endif

/// A web view as a page of the port.
@MainActor
public final class WebKitPage: NSObject, BrowserPage {
    public weak var delegate: (any BrowserPageDelegate)?
    public var content: any WebContent { webKitContent }
    public let profile: any WebProfile
    public let webView: PageView
    private let webKitContent: WebKitContent
    private unowned let engine: WebKitEngine
    private var observations: [NSKeyValueObservation] = []

    init(_ webView: PageView, _ content: WebKitContent, _ profile: any WebProfile, engine: WebKitEngine) {
        self.webView = webView
        self.profile = profile
        webKitContent = content
        self.engine = engine
        super.init()
        webView.page = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observations = [
            observe(\.url, .url), observe(\.title, .title), observe(\.isLoading, .loading), observe(\.estimatedProgress, .progress),
            observe(\.canGoBack, .history), observe(\.canGoForward, .history), observe(\.hasOnlySecureContent, .security),
        ]
    }

    private func observe<Value>(_ path: KeyPath<WKWebView, Value>, _ change: PageChange) -> NSKeyValueObservation {
        (webView as WKWebView).observe(path) { [weak self] _, _ in
            MainActor.assumeIsolated { if let self { self.delegate?.page(self, changed: change) } }
        }
    }

    public var url: URL? { webView.url }
    public var documentURL: URL? { webView.backForwardList.currentItem?.url }
    public var title: String { webView.title ?? "" }
    public var isLoading: Bool { webView.isLoading }
    public var progress: Double { webView.estimatedProgress }
    public var canGoBack: Bool { webView.canGoBack }
    public var canGoForward: Bool { webView.canGoForward }
    public var isSecure: Bool { webView.hasOnlySecureContent }

    public func load(_ request: URLRequest) { webView.load(request) }

    public func perform(_ action: ProgramPageAction) {
        switch action {
        case .back: webView.goBack()
        case .forward: webView.goForward()
        case .reload: webView.reload()
        case .stop: webView.stopLoading()
        }
    }

    public func call(_ body: String, _ arguments: [String: JSHostValue], in world: WebWorld, frame: PageFrame?) async throws -> JSHostValue {
        let arguments = try arguments.mapValues { try JSONSerialization.jsonObject(with: Data($0.jsonString.utf8), options: .fragmentsAllowed) }
        do {
            return JSHostValue(any: try await webView.callAsyncJavaScript(body, arguments: arguments, in: frame?.handle as? WKFrameInfo, contentWorld: world.webKit)) ?? .null
        } catch {
            throw JSHostError("Error", Self.message(of: error))
        }
    }

    public func run(_ script: String, in world: WebWorld, frame: PageFrame?) {
        webView.evaluateJavaScript(script, in: frame?.handle as? WKFrameInfo, in: world.webKit) { _ in }
    }

    public func isPlaying() async -> Bool { await webView.requestMediaPlaybackState() == .playing }
    public func pausePlayback() { webView.pauseAllMediaPlayback() }
    public func runsUnseen() { webView.configuration.preferences.inactiveSchedulingPolicy = .none }
    public func swipesBack(_ on: Bool) { webView.allowsBackForwardNavigationGestures = on }
    public func hide(size: CGSize?) { engine.hide(webView, size) }

    public func close() {
        observations = []
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    static func message(of error: Error) -> String {
        if let error = error as? JSHostError { return error.message }
        return (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
    }

    private func failure(_ error: Error, isProvisional: Bool) -> WebFailure {
        let info = error as NSError
        var certificate: Data?
        if let peer = info.userInfo[NSURLErrorFailingURLPeerTrustErrorKey], CFGetTypeID(peer as CFTypeRef) == SecTrustGetTypeID() {
            certificate = Self.leaf(peer as! SecTrust)
        }
        return WebFailure(url: info.userInfo[NSURLErrorFailingURLErrorKey] as? URL, message: Self.message(of: error),
                          code: info.domain == NSURLErrorDomain ? URLError.Code(rawValue: info.code) : nil,
                          isProvisional: isProvisional, isDownload: info.domain == "WebKitErrorDomain", certificate: certificate)
    }

    private static func leaf(_ trust: SecTrust) -> Data? {
        (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first.map { SecCertificateCopyData($0) as Data }
    }
}

extension WebNavigation {
    @MainActor
    init(_ action: WKNavigationAction) {
        self.init(request: action.request, target: action.targetFrame.map { $0.isMainFrame ? .main : .frame } ?? .window,
                  isLink: action.navigationType == .linkActivated, isDownload: action.shouldPerformDownload)
        #if os(macOS)
        // With Command, or the wheel.
        opensTab = isLink && (action.modifierFlags.contains(.command) || action.buttonNumber == 4)
        opensInFront = action.modifierFlags.contains(.shift)
        #endif
    }
}

extension WebResponse {
    init(_ response: URLResponse, name: String? = nil, canShow: Bool) {
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (name, value) in http?.allHeaderFields ?? [:] {
            if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
        }
        self.init(url: response.url, status: http?.statusCode ?? 200, headers: headers, type: response.mimeType, name: name ?? response.suggestedFilename,
                  size: response.expectedContentLength > 0 ? response.expectedContentLength : nil, canShow: canShow)
    }
}

extension WebKitPage: WKNavigationDelegate, WKUIDelegate {
    public func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust, let leaf = Self.leaf(trust) else { return (.performDefaultHandling, nil) }
        return switch delegate?.page(self, trusts: WebCertificate(host: space.host, port: space.port, leaf: leaf)) {
        case true?: (.useCredential, URLCredential(trust: trust))
        case false?: (.cancelAuthenticationChallenge, nil)
        case nil: (.performDefaultHandling, nil)
        }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let delegate else { return .allow }
        return switch await delegate.page(self, decide: WebNavigation(action)) {
        case .allow: .allow
        case .allowHere: .allowHere
        case .cancel: .cancel
        case .download: .download
        }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let head = WebResponse(response.response, canShow: response.canShowMIMEType)
        guard let delegate else { return head.canShow ? .allow : .cancel }
        return switch await delegate.page(self, decide: head) {
        case .allow: .allow
        case .cancel: .cancel
        case .download: .download
        }
    }

    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { began(download) }
    public func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { began(download) }

    private func began(_ download: WKDownload) {
        let made = WebKitDownload(download)
        if let delegate { delegate.page(self, began: made) } else { made.cancel() }
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { delegate?.pageStarted(self) }
    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { delegate?.pageCommitted(self) }
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { delegate?.pageFinished(self) }
    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        delegate?.page(self, failed: failure(error, isProvisional: false))
    }
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        delegate?.page(self, failed: failure(error, isProvisional: true))
    }
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { delegate?.pageDied(self) }

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let made = delegate?.page(self, opens: WebNavigation(action)) {
            // WebKit's own configuration: the page keeps `window.opener`, and has the same scripts.
            WebKitPage(PageView(frame: .zero, configuration: configuration), webKitContent, profile, engine: engine)
        }
        return (made as? WebKitPage)?.webView
    }

    public func webViewDidClose(_ webView: WKWebView) { delegate?.pageClosed(self) }

    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        _ = await delegate?.page(self, says: message, asks: false, in: PageFrame(frame))
    }

    public func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await delegate?.page(self, says: message, asks: true, in: PageFrame(frame)) ?? false
    }

    #if os(iOS)
    public func webView(_ webView: WKWebView, contextMenuConfigurationForElement info: WKContextMenuElementInfo, completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        guard let entries = info.linkURL.flatMap({ delegate?.page(self, menuFor: $0) }), !entries.isEmpty else { return completionHandler(nil) }
        completionHandler(UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: entries.map { entry in UIAction(title: entry.title, image: UIImage(systemName: entry.symbol)) { _ in entry.run() } })
        })
    }
    #else
    /// The files a page asks for: the system's own window.
    public func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        guard delegate?.pageMayPickFiles(self) == true, let window = webView.window else { return nil }
        let panel = NSOpenPanel()
        (panel.allowsMultipleSelection, panel.canChooseDirectories, panel.canChooseFiles) = (parameters.allowsMultipleSelection, parameters.allowsDirectories, true)
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }
    #endif
}

/// What WebKit saves itself.
@MainActor
final class WebKitDownload: NSObject, PageDownload, WKDownloadDelegate {
    private let download: WKDownload
    private var place: (@MainActor (WebResponse) async -> URL?)?
    private var progress: (@MainActor (Int64, Int64?) -> Void)?
    private var done: (@MainActor (Error?) -> Void)?
    private var observation: NSKeyValueObservation?
    /// WebKit keeps neither the download nor its delegate for the app.
    private var itself: WebKitDownload?

    init(_ download: WKDownload) { self.download = download }

    var url: URL? { download.originalRequest?.url }

    func cancel() {
        download.cancel { _ in }
        end()
    }

    func save(to place: @escaping @MainActor (WebResponse) async -> URL?, progress: @escaping @MainActor (Int64, Int64?) -> Void, done: @escaping @MainActor (Error?) -> Void) {
        (self.place, self.progress, self.done, itself) = (place, progress, done, self)
        download.delegate = self
    }

    private func end() { (place, progress, done, observation, itself) = (nil, nil, nil, nil, nil) }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let file = await place?(WebResponse(response, name: suggestedFilename, canShow: false)) else { return nil }
        observation = download.progress.observe(\.completedUnitCount) { [weak self] progress, _ in
            let done = progress.completedUnitCount, total = progress.totalUnitCount
            Task { @MainActor in self?.progress?(done, total > 0 ? total : nil) }
        }
        return file
    }

    func downloadDidFinish(_ download: WKDownload) {
        let done = done
        end()
        done?(nil)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let done = done
        end()
        done?(error)
    }
}
