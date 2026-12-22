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
                        .accessibilityLabel("結束插件")
                    }
                    ToolbarItem(placement: .primaryAction) {
                        if hasBrowser, hasPage {
                            // A plugin with its own page and a browser: the browser is one tap away.
                            Button { showingBrowser = true } label: { Image(systemName: "safari") }
                                .accessibilityLabel(plugin.manifest.operation?.browser?.title ?? "瀏覽器")
                        } else if !hasBrowser {
                            Button { model.exitPlugin(showDownloads: true) } label: {
                                Image(systemName: "arrow.down.circle")
                            }
                            .accessibilityLabel("結束並查看下載")
                        }
                    }
                }
                .fullScreenCover(isPresented: $showingBrowser) {
                    NavigationStack {
                        RichBrowserView(browser: model.browser(for: plugin))
                            .navigationTitle(plugin.manifest.operation?.browser?.title ?? plugin.manifest.name)
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button { showingBrowser = false } label: { Image(systemName: "chevron.down") }
                                        .accessibilityLabel("收起瀏覽器")
                                }
                            }
                    }
                    .environment(model)
                    .banner(offset: 70)
                    .newTaskSheet(active: true)
                }
        }
        .banner(offset: 70)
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
            RichBrowserView(browser: model.browser(for: plugin))
        } else {
            ContentUnavailableView("這個插件沒有介面", systemImage: "puzzlepiece.extension")
        }
    }
}

/// The plugin's web UI: its own data store, files served from its own folder, navigation locked to it.
struct PluginWebView: UIViewRepresentable {
    let plugin: InstalledPlugin
    let model: AppModel
    /// The page to show; the main page when nil.
    var entry: String?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = model.dataStore(for: plugin.id)
        let plugin = self.plugin
        let service: PluginService = model.pluginService
        config.setURLSchemeHandler(PluginSchemeHandler(root: plugin.directory, allPaths: plugin.manifest.servesPagesFromRuntime) { await service.request(plugin, $0) },
                                   forURLScheme: PluginSchemeHandler.scheme)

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

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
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
            if let credential = await AppModel.shared.webProxy.credential(for: challenge) { return (.useCredential, credential) }
            return (.performDefaultHandling, nil)
        }
    }
}
