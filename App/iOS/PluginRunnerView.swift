import SwiftUI
import WebKit
import DMCore
import DMRuntime

/// Full-screen host for one running plugin. Closing it ends the plugin; its tasks keep going.
struct PluginRunnerView: View {
    @Environment(AppModel.self) private var model
    @Environment(MobileShell.self) private var shell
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
                        Button { shell.exitPlugin(showDownloads: false) } label: {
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
                            Button { shell.exitPlugin(showDownloads: true) } label: {
                                Image(systemName: "arrow.down.circle")
                            }
                            .accessibilityLabel("Stop and View Downloads")
                        }
                    }
                }
                .fullScreenCover(isPresented: $showingBrowser) {
                    NavigationStack {
                        if let browser = model.browser(for: plugin) { RichBrowserView(browser: browser, closeTitle: L("Hide Browser")) { showingBrowser = false } }
                    }
                    .environment(model)
                    .banner(offset: browserBannerOffset)
                    .newTaskSheet(active: true)
                }
        }
        .banner(offset: hasBrowser && !hasPage ? browserBannerOffset : 70)
        .newTaskSheet(active: !showingBrowser)
        // `indium.browser.present()`: the browser comes to the front.
        .onChange(of: hasBrowser ? model.browser(for: plugin)?.window.presentRequests : 0) { _, requests in
            if hasPage, requests != nil { showingBrowser = true }
        }
    }

    @ViewBuilder
    private var content: some View {
        if hasPage {
            PluginWebView(plugin: plugin)
                .ignoresSafeArea(edges: .bottom)
        } else if hasBrowser {
            if let browser = model.browser(for: plugin) {
                RichBrowserView(browser: browser, closeTitle: L("Close \"\(plugin.manifest.name)\"")) { shell.exitPlugin(showDownloads: false) }
            }
        } else {
            ContentUnavailableView("This plug-in has no interface", systemImage: "puzzlepiece.extension")
        }
    }
}
