import DMCore
import DMRuntime
import SwiftUI

/// The window of one running plug-in: its own page, its browser, or both. Closing it ends the plug-in; its tasks go on.
struct PluginWindowView: View {
    @Environment(AppModel.self) private var model
    @Bindable var window: PluginWindow

    var body: some View {
        if let plugin = model.plugins.plugin(window.pluginID) {
            content(plugin)
                .navigationTitle(plugin.manifest.name)
                .banner(offset: 16)
                .newTaskSheet(active: true)
        }
    }

    @ViewBuilder
    private func content(_ plugin: InstalledPlugin) -> some View {
        let hasBrowser = plugin.manifest.showsWebsites, hasPage = plugin.manifest.mainPage != nil && plugin.manifest.website == nil
        if hasPage {
            ZStack {
                PluginWebView(plugin: plugin).opacity(window.showsBrowser ? 0 : 1)
                if hasBrowser, window.showsBrowser { BrowserPane(browser: model.browser(for: plugin)) }
            }
            .toolbar {
                if hasBrowser {
                    ToolbarItem(placement: .navigation) {
                        Picker("Browser", selection: $window.showsBrowser) {
                            Text(plugin.manifest.name).tag(false)
                            Text(plugin.manifest.screen?.browser?.title ?? L("Browser")).tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                }
            }
            // `indium.browser.present()`: the browser comes to the front.
            .onChange(of: hasBrowser ? model.browser(for: plugin).window.presentRequests : 0) { window.showsBrowser = true }
        } else if hasBrowser {
            BrowserPane(browser: model.browser(for: plugin))
        } else {
            ContentUnavailableView("This plug-in has no interface", systemImage: "puzzlepiece.extension")
        }
    }
}

/// A plug-in's browser (`RichBrowser`): the address and the buttons are in the window's toolbar, the tabs under it, the page
/// below, and what the plug-in shows about the page (`operation.browser.toolbar`) beside it.
struct BrowserPane: View {
    @Environment(AppModel.self) private var model
    @Environment(DesktopShell.self) private var shell
    let browser: RichBrowser
    @State private var address = ""
    @State private var editing = false
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if browser.tabs.count > 1, !browser.isSingle {
                TabStrip(browser: browser)
                Divider()
            }
            if let tab = browser.active, let failure = tab.failure {
                PageFailureStrip(failure: failure) { tab.load(failure.url) } close: { tab.failure = nil }
                Divider()
            }
            HStack(spacing: 0) {
                page
                if let item = browser.window.panel {
                    Divider()
                    ToolbarPanel(plugin: browser.plugin, item: item).frame(width: 340).id(item.id)
                }
            }
        }
        .toolbar { controls }
        .background { shortcuts }
        .onAppear {
            browser.window.isPresented = true
            if browser.tabs.isEmpty { browser.open() } else { browser.active?.wake() }
        }
        .onDisappear {
            browser.window.isPresented = false
            // The tabs stay for the next time, but nobody wants to hear them.
            for tab in browser.tabs { tab.page?.pausePlayback() }
        }
        .alert("Download", isPresented: Binding(get: { browser.window.confirmation != nil }, set: { if !$0 { browser.window.confirmation?.answer(false) } }),
               presenting: browser.window.confirmation) { confirmation in
            Button("Download") { confirmation.answer(true) }
            Button("Cancel", role: .cancel) { confirmation.answer(false) }
        } message: { Text($0.message) }
    }

    @ViewBuilder
    private var page: some View {
        if let tab = browser.active {
            TabPageView(tab: tab)
                .id(tab.id)
                .overlay {
                    if let problem = tab.certificateProblem {
                        CertificateWarningView(problem: problem) { tab.certificateProblem = nil } proceed: { tab.proceedPastWarning() }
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

    // MARK: The toolbar

    @ToolbarContentBuilder
    private var controls: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            if let popup = browser.popup {
                Button("Close Pop-up", systemImage: "xmark") { browser.close(popup) }
            }
            Button("Back", systemImage: "chevron.backward") { browser.active?.page?.perform(.back) }.disabled(browser.active?.canGoBack != true)
            Button("Forward", systemImage: "chevron.forward") { browser.active?.page?.perform(.forward) }.disabled(browser.active?.canGoForward != true)
        }
        ToolbarItem(placement: .principal) { addressField.frame(minWidth: 220, idealWidth: 520, maxWidth: 640).modifier(AddressFrame()) }
        ToolbarItemGroup(placement: .primaryAction) {
            ForEach(items) { item in
                Button { press(item) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: item.icon ?? "puzzlepiece.extension")
                        if let badge = browser.badges[item.id] {
                            Text(verbatim: badge).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 1).background(.tint, in: Capsule())
                        }
                    }
                }
                .help(item.title ?? item.id)
                .accessibilityLabel(item.title ?? item.id)
                .disabled(item.panel == nil && !browser.hasOperationLogic)
            }
            if browser.plugin.manifest.screen?.browser?.attach != nil { ScriptsMenu(browser: browser).labelStyle(.iconOnly).help("Userscripts") }
            if !browser.isSingle { Button("New Tab", systemImage: "plus") { browser.open() }.help("New Tab") }
            Button("Download List", systemImage: "arrow.down.circle") {
                shell.showDownloads()
            }
            .help("Download List")
        }
    }

    private var items: [PluginToolbarItem] { browser.plugin.manifest.screen?.browser?.toolbar ?? [] }

    /// A panel opens and closes; a button without one is the operation logic's (`toolbar` event).
    private func press(_ item: PluginToolbarItem) {
        if item.panel == nil { browser.pressed(item) } else { browser.window.panel = browser.window.panel?.id == item.id ? nil : item }
    }

    /// The warning is about where the tab was going, not the page under it.
    private var url: URL? { browser.active?.certificateProblem?.url ?? browser.active?.url }
    private var warned: Bool { browser.active?.certificateProblem != nil }
    /// A certificate nobody vouches for: said in words, beside the host.
    private var unsafe: Bool { warned || model.certificates.isAccepted(url, pluginID: browser.plugin.id) }

    private var addressField: some View {
        HStack(spacing: 6) {
            if editing {
                TextField("Search or enter address", text: $address)
                    .textFieldStyle(.plain)
                    .focused($addressFocused)
                    .onAppear { addressFocused = true }
                    .onChange(of: addressFocused) { if !addressFocused { editing = false } }
                    .onSubmit {
                        browser.go(address)
                        editing = false
                    }
                    .onExitCommand { editing = false }
            } else {
                security
                Spacer(minLength: 0)
                // The real host, which a page can't change.
                Text(verbatim: url.map { $0.host ?? $0.absoluteString } ?? L("Search or enter address"))
                    .lineLimit(1).truncationMode(.head).foregroundStyle(url == nil ? .secondary : .primary)
                Spacer(minLength: 0)
                if let tab = browser.active, tab.url != nil || warned {
                    Button {
                        if tab.isLoading { tab.page?.perform(.stop) } else { reload() }
                    } label: { Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise") }
                        .buttonStyle(.plain)
                        .help(tab.isLoading ? "Stop" : "Reload")
                        .accessibilityLabel(tab.isLoading ? "Stop" : "Reload")
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .overlay(alignment: .bottomLeading) {
            if let tab = browser.active, tab.isLoading {
                GeometryReader { space in
                    Rectangle().fill(.tint).frame(width: space.size.width * tab.progress, height: 2).frame(maxHeight: .infinity, alignment: .bottom)
                }
                .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { edit() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(url.map { L("Address: \($0.absoluteString)") } ?? L("No address"))
    }

    @ViewBuilder
    private var security: some View {
        if unsafe {
            Menu {
                if !warned, let url {
                    // The way back, as long as the certificate is accepted.
                    Section("You allowed this site's certificate, which is why it connects.") {
                        Button("Stop Allowing", role: .destructive) {
                            model.certificates.revoke(url, pluginID: browser.plugin.id)
                            model.webProxy.dropConnections(to: url)
                            browser.active?.load(url)
                        }
                    }
                }
            } label: { Label("Not Secure", systemImage: "exclamationmark.triangle.fill").labelStyle(.titleAndIcon).foregroundStyle(.red) }
                .menuStyle(.borderlessButton).fixedSize()
        } else {
            switch url?.scheme?.lowercased() {
            case "https": Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityLabel("Secure connection")
            case "http": Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityLabel("Not a secure connection")
            case nil: Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            default: Image(systemName: "globe").foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
    }

    private func edit() {
        guard !browser.isSingle, !editing else { return }
        address = url?.absoluteString ?? ""
        editing = true
    }

    private func reload() {
        guard let tab = browser.active else { return }
        if let problem = tab.certificateProblem { tab.load(problem.url) } else { tab.page?.perform(.reload) }
    }

    /// The keys every browser has.
    private var shortcuts: some View {
        Group {
            Button("") { edit() }.keyboardShortcut("l")
            Button("") { reload() }.keyboardShortcut("r")
            Button("") { browser.active?.page?.perform(.back) }.keyboardShortcut("[")
            Button("") { browser.active?.page?.perform(.forward) }.keyboardShortcut("]")
            if !browser.isSingle {
                Button("") { browser.open() }.keyboardShortcut("t")
                Button("") { step(1) }.keyboardShortcut("]", modifiers: [.command, .shift])
                Button("") { step(-1) }.keyboardShortcut("[", modifiers: [.command, .shift])
            }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func step(_ step: Int) {
        guard let index = browser.tabs.firstIndex(where: { $0.id == browser.activeID }), browser.tabs.count > 1 else { return }
        browser.activate(browser.tabs[(index + step + browser.tabs.count) % browser.tabs.count])
    }
}

/// Before macOS 26 a toolbar has no frames.
private struct AddressFrame: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) { content } else {
            content.background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8)).clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// The open tabs, side by side.
private struct TabStrip: View {
    let browser: RichBrowser

    var body: some View {
        HStack(spacing: 1) {
            ForEach(browser.tabs) { TabButton(tab: $0, browser: browser) }
        }
        .frame(height: 30)
        .background(.quaternary)
    }

    private struct TabButton: View {
        let tab: BrowserTab
        let browser: RichBrowser
        @State private var hovers = false

        var body: some View {
            let isActive = tab.id == browser.activeID
            Button { browser.activate(tab) } label: {
                Text(tab.displayTitle).font(.callout).lineLimit(1).foregroundStyle(isActive ? .primary : .secondary)
                    .padding(.horizontal, 26)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // The one in front is part of the page under it.
            .background(isActive ? AnyShapeStyle(.background) : hovers ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
            .overlay(alignment: .leading) {
                if hovers || isActive {
                    Button { browser.close(tab) } label: { Image(systemName: "xmark").font(.caption2.weight(.semibold)).frame(width: 18, height: 18).contentShape(Rectangle()) }
                        .buttonStyle(.plain).padding(.leading, 6)
                        .accessibilityLabel("Close Tab \(tab.displayTitle)")
                }
            }
            .onHover { hovers = $0 }
            .help(tab.displayTitle)
        }
    }
}

/// Shows the active tab's web view.
private struct TabPageView: NSViewRepresentable {
    let tab: BrowserTab

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        if let page = tab.wake() { view.hold(page.view) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if !tab.isHandedOver, let page = tab.page { view.hold(page.view) }
    }
}
