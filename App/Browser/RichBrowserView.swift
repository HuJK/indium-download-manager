import SwiftUI
import WebKit
import DMCore

/// The app-drawn browser of a plugin (plan section 1.8): the page fills the screen, and the app's
/// controls float over its bottom end (`BrowserBar`): the real host with a lock, back, a menu, and the
/// plugin's toolbar buttons.
/// For a plugin whose screen is one website (`isSingle`) the bar only shows the host, and there are no
/// tabs; a window the site opens covers it until it is closed.
struct RichBrowserView: View {
    let browser: RichBrowser
    /// Leaving the browser: the last entry of its menu.
    let closeTitle: String
    let close: () -> Void
    @State private var showingTabs = false
    @State private var editing = false
    @State private var compact = false

    var body: some View {
        ZStack(alignment: .bottom) {
            page
            if editing {
                Color.black.opacity(0.2).ignoresSafeArea()
                    .onTapGesture { editing = false }
                    .accessibilityHidden(true)
            }
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                BrowserBar(browser: browser, closeTitle: closeTitle, close: close,
                           editing: $editing, compact: $compact, showingTabs: $showingTabs)
            }
            // Above the keyboard for the address only: a page's own fields keep the room.
            .ignoresSafeArea(editing ? [] : .keyboard, edges: .bottom)
        }
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            browser.isPresented = true
            if browser.tabs.isEmpty { browser.open() } else { browser.active?.wake() }
        }
        .onDisappear { browser.isPresented = false }
        // Another page, or something to say about this one: all controls.
        .onChange(of: browser.active?.url) { _, _ in compact = false }
        .onChange(of: browser.activeID) { _, _ in compact = false }
        .onChange(of: browser.active?.failure) { _, failure in if failure != nil { compact = false } }
        .onChange(of: browser.active?.certificateProblem) { _, problem in if problem != nil { compact = false } }
        .sheet(isPresented: $showingTabs) {
            TabOverview(browser: browser)
        }
        .sheet(item: Binding(get: { browser.panel }, set: { browser.panel = $0 })) { item in
            ToolbarPanel(plugin: browser.plugin, item: item)
                .presentationDetents([.medium, .large])
                // The panel is on top now, so the new-task window opens over it.
                .newTaskSheet(active: true)
        }
        .alert("下載", isPresented: Binding(get: { browser.confirmation != nil },
                                           set: { if !$0 { browser.confirmation?.answer(false) } }),
               presenting: browser.confirmation) { c in
            Button("下載") { c.answer(true) }
            Button("取消", role: .cancel) { c.answer(false) }
        } message: { c in
            Text(c.message)
        }
    }

    @ViewBuilder
    private var page: some View {
        if let tab = browser.active {
            TabWebView(tab: tab) { down in
                guard down != compact, !editing, !UIAccessibility.isVoiceOverRunning else { return }
                withAnimation(.snappy(duration: 0.25)) { compact = down }
            }
            .id(tab.id)
            .ignoresSafeArea(.container, edges: .bottom)
            .ignoresSafeArea(.keyboard)
            .overlay {
                if let problem = tab.certificateProblem {
                    CertificateWarningView(problem: problem) {
                        tab.certificateProblem = nil
                    } proceed: {
                        tab.proceedPastWarning()
                    }
                    .id(problem.fingerprint + problem.host)
                }
            }
        } else {
            ContentUnavailableView {
                Label("沒有分頁", systemImage: "square.on.square")
            } actions: {
                Button("開新分頁") { browser.open() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Shows the active tab's web view, to the bottom edge of the screen. The page is told what the
/// controls cover, as part of the safe area: its end scrolls clear of them, and what it fixes to the
/// bottom stays above.
private struct TabWebView: UIViewControllerRepresentable {
    let tab: BrowserTab
    /// The user scrolls down the page (true), or back up (false).
    let scrolled: (Bool) -> Void

    func makeUIViewController(context: Context) -> WebContainer {
        let container = WebContainer()
        container.additionalSafeAreaInsets.bottom = BrowserBar.height
        container.scrolled = scrolled
        if let webView = tab.wake() { container.embed(webView) }
        return container
    }

    func updateUIViewController(_ container: WebContainer, context: Context) {
        container.scrolled = scrolled
        if !tab.isHandedOver, let webView = tab.webView { container.embed(webView) }
    }
}

private final class WebContainer: UIViewController {
    var scrolled: ((Bool) -> Void)?
    private weak var webView: WKWebView?
    private var observation: NSKeyValueObservation?
    private var last: CGFloat = 0
    /// How far the finger went one way; turning around starts again.
    private var travel: CGFloat = 0

    func embed(_ webView: WKWebView) {
        guard webView.superview !== view else { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        self.webView = webView
        tellWhatIsCovered()
        last = webView.scrollView.contentOffset.y
        observation = webView.scrollView.observe(\.contentOffset) { [weak self] scrollView, _ in
            MainActor.assumeIsolated { self?.moved(scrollView) }
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        tellWhatIsCovered()
    }

    /// The safe area alone reaches a page only once it scrolls: until then, after a reload, what the
    /// page fixes to the bottom would sit under the controls (seen on iOS 27).
    private func tellWhatIsCovered() {
        if #available(iOS 26.0, *) { webView?.obscuredContentInsets = view.safeAreaInsets }
    }

    private func moved(_ scrollView: UIScrollView) {
        let y = scrollView.contentOffset.y
        defer { last = y }
        // The top always shows the controls. Pages without much to scroll keep them.
        let top = -scrollView.adjustedContentInset.top
        let end = scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height
        guard y > top + 12, end - top > 160 else {
            travel = 0
            scrolled?(false)
            return
        }
        // Only the user's own scrolling, and not the bounce at the end.
        guard scrollView.isTracking || scrollView.isDecelerating, y < end else { return }
        let step = y - last
        travel = (step < 0) == (travel < 0) ? travel + step : step
        if travel > 30 { scrolled?(true) } else if travel < -30 { scrolled?(false) }
    }
}

/// All tabs as cards: tap to switch, ✕ to close, ＋ for a new one.
private struct TabOverview: View {
    let browser: RichBrowser
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                    ForEach(browser.tabs) { tab in
                        card(tab)
                    }
                }
                .padding()
            }
            .navigationTitle("\(browser.tabs.count) 個分頁")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        browser.open()
                        dismiss()
                    } label: { Label("新分頁", systemImage: "plus") }
                }
            }
            .task {
                for tab in browser.tabs where tab.webView?.window != nil || tab.id == browser.activeID {
                    if let webView = tab.webView {
                        tab.snapshot = try? await webView.takeSnapshot(configuration: nil)
                    }
                }
            }
        }
    }

    private func card(_ tab: BrowserTab) -> some View {
        Button {
            browser.activate(tab)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                ZStack {
                    Color(.secondarySystemBackground)
                    if let image = tab.snapshot {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "globe").font(.largeTitle).foregroundStyle(.tertiary)
                    }
                }
                .frame(height: 180)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(tab.id == browser.activeID ? Color.accentColor : .clear, lineWidth: 3)
                }
                Text(tab.displayTitle).font(.caption).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            Button { browser.close(tab) } label: {
                Image(systemName: "xmark.circle.fill").font(.title3).symbolRenderingMode(.hierarchical)
            }
            .padding(6)
            .accessibilityLabel("關閉分頁 \(tab.displayTitle)")
        }
    }
}

/// A toolbar button's panel: a page of the plugin (`ext://`), rising from the bottom.
private struct ToolbarPanel: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin
    let item: PluginToolbarItem

    var body: some View {
        NavigationStack {
            PluginWebView(plugin: plugin, model: model, entry: item.panel ?? "index.html")
                .navigationTitle(item.title ?? plugin.manifest.name)
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// The 「使用者腳本」 part of the browser's menu (plan section 14, 油猴腳本的相容): the script plugins this browser lets run that
/// fit the page, each with a tick. Loading by itself (`auto`) starts ticked; the user's choice is kept
/// per browser.
struct ScriptsMenu: View {
    @Environment(AppModel.self) private var model
    let browser: RichBrowser

    var body: some View {
        let _ = browser.scriptsVersion
        let all = browser.attachableScripts
        let url = browser.active?.pageURL
        let here = url.map { u in all.filter { $0.applies(to: u) } } ?? []
        Menu {
            if here.isEmpty {
                Text(all.isEmpty ? "沒有安裝這個瀏覽器開放的腳本" : "這一頁沒有可用的腳本")
            } else {
                Section("這一頁可用的腳本") {
                    ForEach(here) { script in
                        // A Toggle with a second line draws no tick in a menu (iOS 26), so the state is the icon.
                        let on = browser.isOn(script)
                        Button { browser.setScript(script, on: !on) } label: {
                            Text(script.plugin.manifest.name)
                            Text(note(script))
                            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        }
                        .accessibilityValue(on ? "已勾選" : "未勾選")
                    }
                }
                // `@run-at context-menu`: on scripts that run when chosen here (Tampermonkey 5.6 too).
                let onDemand = here.filter { browser.isOn($0) && Self.isMenuScript($0) }
                if !onDemand.isEmpty {
                    Section("在這一頁執行") {
                        ForEach(onDemand) { script in
                            Button { browser.runMenuScript(script) } label: {
                                Label(script.plugin.manifest.name, systemImage: "play")
                            }
                        }
                    }
                }
                // What the running scripts registered (`GM_registerMenuCommand`).
                ForEach(here.filter { browser.isOn($0) }) { script in
                    let commands = model.userscripts.menuCommands(script: script.id, in: browser.active?.webView)
                    if !commands.isEmpty {
                        Section(script.plugin.manifest.name) {
                            ForEach(commands) { command in
                                Button { model.userscripts.run(command) } label: {
                                    Text(command.caption)
                                    if let title = command.title { Text(title) }
                                }
                            }
                        }
                    }
                }
            }
            if all.count > here.count {
                Text("另有 \(all.count - here.count) 個腳本不適用這一頁")
            }
        } label: {
            Label("使用者腳本", systemImage: "curlybraces")
        }
        .menuOrder(.fixed)
    }

    /// How many scripts run on the page now.
    static func running(in browser: RichBrowser) -> Int {
        let _ = browser.scriptsVersion
        guard let url = browser.active?.pageURL else { return 0 }
        return browser.attachableScripts.filter { $0.applies(to: url) && browser.isOn($0) }.count
    }

    private func note(_ script: AttachableScript) -> String {
        if script.revoked, let warning = model.markets.revocationMessage(script.plugin) { return warning }
        if Self.isMenuScript(script) { return "勾選後可以從這個選單執行" }
        return script.mode == .auto ? "自動載入" : "勾選後載入"
    }

    static func isMenuScript(_ script: AttachableScript) -> Bool {
        script.plugin.manifest.attachedScripts.contains { $0.runAt == "menu" }
    }
}
