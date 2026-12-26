import SwiftUI
import WebKit
import DMCore
import DMWeb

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
            browser.window.isPresented = true
            browser.window.leaves = { TabPictures.shared.take($0) }
            if browser.tabs.isEmpty { browser.open() } else { browser.active?.wake() }
        }
        .onDisappear { browser.window.isPresented = false }
        // Another page, or something to say about this one: all controls.
        .onChange(of: browser.active?.url) { _, _ in compact = false }
        .onChange(of: browser.activeID) { _, _ in compact = false }
        .onChange(of: browser.active?.failure) { _, failure in if failure != nil { compact = false } }
        .onChange(of: browser.active?.certificateProblem) { _, problem in if problem != nil { compact = false } }
        .sheet(isPresented: $showingTabs) {
            TabOverview(browser: browser)
        }
        .sheet(item: Binding(get: { browser.window.panel }, set: { browser.window.panel = $0 })) { item in
            ToolbarPanel(plugin: browser.plugin, item: item)
                .presentationDetents([.medium, .large])
                // The panel is on top now, so the new-task window opens over it.
                .newTaskSheet(active: true)
        }
        .alert("Download", isPresented: Binding(get: { browser.window.confirmation != nil },
                                           set: { if !$0 { browser.window.confirmation?.answer(false) } }),
               presenting: browser.window.confirmation) { c in
            Button("Download") { c.answer(true) }
            Button("Cancel", role: .cancel) { c.answer(false) }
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
                    CertificateWarningView(problem: problem, bottom: BrowserBar.height) {
                        tab.certificateProblem = nil
                    } proceed: {
                        tab.proceedPastWarning()
                    }
                    .id(problem.fingerprint + problem.host)
                }
            }
        } else {
            ContentUnavailableView {
                Label("No Tabs", systemImage: "square.on.square")
            } actions: {
                Button("Open New Tab") { browser.open() }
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
        if let page = tab.wake() { container.embed(page.view) }
        return container
    }

    func updateUIViewController(_ container: WebContainer, context: Context) {
        container.scrolled = scrolled
        if !tab.isHandedOver, let page = tab.page { container.embed(page.view) }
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

/// The pictures of the tabs, taken while a page is still on screen.
@MainActor
@Observable
private final class TabPictures {
    static let shared = TabPictures()
    private(set) var all: [UUID: UIImage] = [:]

    func take(_ tab: BrowserTab) {
        guard let view = tab.page?.view, view.window != nil else { return }
        view.takeSnapshot(with: nil) { [weak self] image, _ in
            MainActor.assumeIsolated { if let image { self?.all[tab.id] = image } }
        }
    }

    func forget(but tabs: [BrowserTab]) {
        let known = Set(tabs.map(\.id))
        for id in all.keys where !known.contains(id) { all[id] = nil }
    }
}

/// All tabs as cards: tap to switch, x to close, + for a new one.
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
            .navigationTitle("\(browser.tabs.count) Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        browser.open()
                        dismiss()
                    } label: { Label("New Tab", systemImage: "plus") }
                }
            }
            .task {
                TabPictures.shared.forget(but: browser.tabs)
                browser.tabs.forEach(TabPictures.shared.take)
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
                    if let image = TabPictures.shared.all[tab.id] {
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
            .accessibilityLabel("Close Tab \(tab.displayTitle)")
        }
    }
}
