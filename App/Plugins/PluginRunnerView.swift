import SwiftUI
import WebKit
import DMCore
import DMRuntime

/// Full-screen host for one running plugin. Closing it ends the plugin; its tasks keep going.
struct PluginRunnerView: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin

    @State private var showingBrowser = false

    private var hasBrowser: Bool { plugin.manifest.showsWebsites }
    /// Its own page (`ext://`), not a website.
    private var hasPage: Bool { plugin.manifest.mainPage != nil && plugin.manifest.website == nil }

    /// Above the browser's floating controls, and the plugin's own buttons when it has some.
    private var browserBannerOffset: CGFloat {
        BrowserBar.height + 12 + (plugin.manifest.screen?.browser?.toolbar?.isEmpty == false ? 48 : 0)
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(plugin.manifest.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { model.exitPlugin(showDownloads: false) } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("Stop Plug-in")
                    }
                    ToolbarItem(placement: .primaryAction) {
                        if hasBrowser, hasPage {
                            // A plugin with its own page and a browser: the browser is one tap away.
                            Button { showingBrowser = true } label: { Image(systemName: "safari") }
                                .accessibilityLabel(plugin.manifest.screen?.browser?.title ?? L("Browser"))
                        } else if !hasBrowser {
                            Button { model.exitPlugin(showDownloads: true) } label: {
                                Image(systemName: "arrow.down.circle")
                            }
                            .accessibilityLabel("Stop and View Downloads")
                        }
                    }
                }
                .fullScreenCover(isPresented: $showingBrowser) {
                    NavigationStack {
                        RichBrowserView(browser: model.browser(for: plugin), closeTitle: L("Hide Browser")) { showingBrowser = false }
                    }
                    .environment(model)
                    .banner(offset: browserBannerOffset)
                    .newTaskSheet(active: true)
                }
        }
        .banner(offset: hasBrowser && !hasPage ? browserBannerOffset : 70)
        .newTaskSheet(active: !showingBrowser)
        // `indium.browser.present()`: the browser comes to the front.
        .onChange(of: hasBrowser ? model.browser(for: plugin).presentRequests : 0) { _, _ in
            if hasPage { showingBrowser = true }
        }
    }

    @ViewBuilder
    private var content: some View {
        if hasPage {
            PluginWebView(plugin: plugin, model: model)
                .ignoresSafeArea(edges: .bottom)
        } else if hasBrowser {
            RichBrowserView(browser: model.browser(for: plugin), closeTitle: L("Close \"\(plugin.manifest.name)\"")) {
                model.exitPlugin(showDownloads: false)
            }
        } else {
            ContentUnavailableView("This plug-in has no interface", systemImage: "puzzlepiece.extension")
        }
    }
}

/// The plugin's web UI: its own data store, files served from its own folder, navigation locked to it.
struct PluginWebView: UIViewRepresentable {
    let plugin: InstalledPlugin
    let model: AppModel
    /// The page to show; the main page when nil.
    var entry: String?
    /// The page asks the user this (`indium.prompt.page`): it has `indiumPrompt`.
    var question: ProgramQuestion?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.websiteDataStore = model.dataStore(for: plugin.id)
        let plugin = self.plugin
        let service: PluginService = model.pluginService
        context.coordinator.hold = service.operationHost.hold(plugin)
        config.setURLSchemeHandler(PluginSchemeHandler(root: plugin.directory, allPaths: plugin.manifest.servesPagesFromRuntime) { await service.request(plugin, $0) },
                                   forURLScheme: PluginSchemeHandler.scheme)

        if let question { PromptAnswer.add(question, to: config.userContentController) }

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        #if DEBUG
        webView.isInspectable = true
        #endif
        let entry = self.entry ?? plugin.manifest.mainPage?.entry ?? "index.html"
        let host = PluginSchemeHandler.host(for: plugin.id)
        if let url = URL(string: "\(PluginSchemeHandler.scheme)://\(host)/\(entry)") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) { coordinator.hold?.end() }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        /// The plugin's program is there as long as the page is.
        var hold: InterfaceHold?

        /// Plugin pages may only navigate within their own ext:// origin.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            let scheme = action.request.url?.scheme?.lowercased()
            return scheme == PluginSchemeHandler.scheme || action.request.url?.absoluteString == "about:blank"
                ? .allow : .cancel
        }

        /// No popups or new windows.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            nil
        }

        /// Pages behind the local proxy see its own leaf for each host (plan section 10).
        func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
            -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            if let credential = AppModel.shared.webProxy.credential(for: challenge) { return (.useCredential, credential) }
            return (.performDefaultHandling, nil)
        }
    }
}

/// `indiumPrompt` in a plugin's own page that asks the user something: `params`, `done(value)`, `cancel()`.
private final class PromptAnswer: NSObject, WKScriptMessageHandler {
    private static let name = "indiumPrompt"
    private weak var question: ProgramQuestion?

    static func add(_ question: ProgramQuestion, to controller: WKUserContentController) {
        let answer = PromptAnswer()
        answer.question = question
        controller.add(answer, contentWorld: .page, name: name)
        let params = (try? JSONEncoder().encode(question.prompt.params ?? .null)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        controller.addUserScript(WKUserScript(source: """
        (() => {
          const post = (text) => window.webkit.messageHandlers.\(name).postMessage(text);
          Object.defineProperty(window, 'indiumPrompt', { value: Object.freeze({
            params: \(params),
            done: (value) => post(JSON.stringify({ value: value === undefined ? null : value })),
            cancel: () => post('null'),
          }) });
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard let text = message.body as? String, text.utf8.count <= 4 << 20,
                  let answer = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return }
            question?.answer(answer["value"])
        }
    }
}
