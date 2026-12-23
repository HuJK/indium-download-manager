import SwiftUI
import WebKit
import DMCore

extension View {
    /// Controls that float over a page: glass where the system has it.
    @ViewBuilder
    func floating<S: InsettableShape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.interactive(), in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(Color(.separator), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.14), radius: 8, y: 2)
        }
    }
}

/// The browser's controls, floating over the bottom of the page and arranged as in Safari (user
/// decision 2026-12-23): back and forward; the address, with the menu at its start and reload at its
/// end; the tabs. A plugin's own buttons (`operation.browser.toolbar`) sit above them. Scrolling down
/// leaves only the host.
struct BrowserBar: View {
    @Environment(AppModel.self) private var model
    let browser: RichBrowser
    let closeTitle: String
    let close: () -> Void
    @Binding var editing: Bool
    @Binding var compact: Bool
    @Binding var showingTabs: Bool
    @State private var address = ""
    /// Not the same as `editing`: a focus set while no field is on screen is dropped, so the field asks
    /// for it once it appears.
    @FocusState private var addressFocused: Bool

    /// What a page keeps clear of at its bottom end, above the home indicator.
    static let height: CGFloat = 58
    private static let control: CGFloat = 46
    /// The buttons at the two ends of the address.
    private static let side: CGFloat = 42

    var body: some View {
        VStack(spacing: 8) {
            if let tab = browser.active, let failure = tab.failure {
                PageFailureStrip(failure: failure) {
                    tab.load(failure.url)
                } close: {
                    tab.failure = nil
                }
                .floating(in: RoundedRectangle(cornerRadius: 20))
            }
            if !editing, !toolbar.isEmpty {
                pluginButtons.frame(maxWidth: .infinity, alignment: .trailing)
            }
            if editing {
                addressEditor
            } else if compact {
                hostPill
            } else {
                HStack(spacing: 8) {
                    historyButtons
                    addressPill
                    if !browser.isSingle { tabsButton }
                }
            }
        }
        .frame(maxWidth: 560)
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    // MARK: Address

    /// The warning is about where the tab was going, not the page under it.
    private var url: URL? { browser.active?.certificateProblem?.url ?? browser.active?.url }
    private var warned: Bool { browser.active?.certificateProblem != nil }

    /// The real host, which a page can't change.
    private var host: String {
        url.map { $0.host ?? $0.absoluteString } ?? (browser.isSingle ? browser.plugin.manifest.name : "搜尋或輸入網址")
    }

    private var addressPill: some View {
        HStack(spacing: 0) {
            menu
            let label = hostLabel
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            if browser.isSingle {
                label.accessibilityElement(children: .combine).accessibilityLabel("網站：\(host)")
            } else {
                Button {
                    address = url?.absoluteString ?? ""
                    withAnimation(.snappy(duration: 0.25)) { editing = true }
                } label: { label }
                .buttonStyle(.plain)
                .accessibilityLabel((unsafe ? "不安全，" : "") + "網址：\(url?.absoluteString ?? "沒有")")
            }
            Group {
                if let tab = browser.active, tab.url != nil || warned {
                    Button {
                        if tab.isLoading { tab.webView?.stopLoading() } else if let problem = tab.certificateProblem { tab.load(problem.url) } else { tab.webView?.reload() }
                    } label: {
                        Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise").font(.callout.weight(.medium))
                            .frame(width: Self.side, height: Self.control).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.isLoading ? "停止" : "重新載入")
                } else {
                    // The host stays in the middle.
                    Color.clear.frame(width: Self.side, height: 1)
                }
            }
        }
        .frame(height: Self.control)
        .overlay(alignment: .bottomLeading) { progress }
        .clipShape(Capsule())
        .floating(in: Capsule())
    }

    /// A certificate nobody vouches for: said in words, under the host.
    private var unsafe: Bool { warned || model.certificates.isAccepted(url, pluginID: browser.plugin.id) }

    private var hostLabel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                if !unsafe { securityIcon.font(.caption) }
                Text(verbatim: host)
                    .lineLimit(1).truncationMode(.head).minimumScaleFactor(0.85)
                    .foregroundStyle(url == nil ? .secondary : .primary)
            }
            if unsafe {
                Label("不安全", systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(.titleAndIcon).font(.caption2.weight(.semibold)).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private var progress: some View {
        if let tab = browser.active, tab.isLoading {
            GeometryReader { space in
                Rectangle().fill(.tint).frame(width: space.size.width * tab.progress, height: 2.5)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .animation(.easeOut(duration: 0.2), value: tab.progress)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var securityIcon: some View {
        switch url?.scheme?.lowercased() {
        case "https": Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityLabel("安全連線")
        case "http": Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityLabel("不是安全連線")
        case nil: Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
        default: Image(systemName: "globe").foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }

    /// While reading: the host and whether the connection is safe; a tap brings the rest back.
    private var hostPill: some View {
        Button { withAnimation(.snappy(duration: 0.25)) { compact = false } } label: {
            HStack(spacing: 5) {
                if unsafe {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityLabel("不安全")
                } else {
                    securityIcon
                }
                Text(verbatim: host).lineLimit(1).truncationMode(.head)
            }
            .font(.footnote)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .floating(in: Capsule())
        .accessibilityHint("顯示工具列")
    }

    private var addressEditor: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.footnote).foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("搜尋或輸入網址", text: $address)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onAppear { addressFocused = true }
                    .onChange(of: addressFocused) { _, focused in
                        if !focused { withAnimation(.snappy(duration: 0.25)) { editing = false } }
                    }
                    .onSubmit {
                        browser.go(address)
                        editing = false
                    }
                if !address.isEmpty {
                    Button { address = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).accessibilityLabel("清除")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: Self.control)
            .floating(in: Capsule())
            circle("xmark", label: "取消") { withAnimation(.snappy(duration: 0.25)) { editing = false } }
        }
    }

    // MARK: Buttons

    private func circle(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.body.weight(.medium))
                .frame(width: Self.control, height: Self.control).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .floating(in: Circle())
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private var historyButtons: some View {
        if let popup = browser.popup {
            circle("xmark", label: "關閉彈出視窗") { browser.close(popup) }
        } else {
            HStack(spacing: 0) {
                arrow("chevron.backward", label: "上一頁", on: browser.active?.canGoBack ?? false) { $0.goBack() }
                arrow("chevron.forward", label: "下一頁", on: browser.active?.canGoForward ?? false) { $0.goForward() }
            }
            .padding(.horizontal, 3)
            .floating(in: Capsule())
        }
    }

    private func arrow(_ icon: String, label: String, on: Bool, go: @escaping (WKWebView) -> Void) -> some View {
        Button { if let webView = browser.active?.webView { go(webView) } } label: {
            Image(systemName: icon).font(.body.weight(.medium))
                .foregroundStyle(on ? .primary : .tertiary)
                .frame(width: 38, height: Self.control).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!on)
        .accessibilityLabel(label)
    }

    private var tabsButton: some View {
        Button { showingTabs = true } label: {
            Text("\(browser.tabs.count)")
                .font(.system(size: 12, weight: .bold, design: .rounded).monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.7)
                .padding(.horizontal, 2)
                .frame(width: 22, height: 22)
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.primary, lineWidth: 1.8) }
                .frame(width: Self.control, height: Self.control).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .floating(in: Circle())
        .accessibilityLabel("分頁，\(browser.tabs.count) 個")
    }

    private var toolbar: [PluginToolbarItem] { browser.plugin.manifest.operation?.browser?.toolbar ?? [] }

    /// The plugin's own buttons, with the numbers its operation logic sets. A single one has room for its name.
    private var pluginButtons: some View {
        HStack(spacing: 0) {
            ForEach(toolbar) { item in
                Button {
                    // A panel opens; a button without one is the operation logic's (`toolbar` event).
                    if item.panel != nil { browser.panel = item } else { browser.pressed(item) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.icon ?? "puzzlepiece.extension").font(.callout.weight(.medium)).foregroundStyle(.tint)
                        if toolbar.count == 1, !compact, let title = item.title { Text(verbatim: title).font(.footnote).lineLimit(1) }
                        if let badge = browser.badges[item.id] {
                            Text(verbatim: badge).font(.caption.weight(.bold).monospacedDigit()).foregroundStyle(.white)
                                .padding(.horizontal, 7).padding(.vertical, 2).background(.tint, in: Capsule())
                        }
                    }
                    .padding(.horizontal, 12).frame(minWidth: 44, minHeight: 40).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title ?? item.id)
                .accessibilityValue(browser.badges[item.id] ?? "")
                .disabled(item.panel == nil && !browser.hasOperationLogic)
            }
        }
        .floating(in: Capsule())
    }

    /// At the start of the address, as in Safari.
    private var menu: some View {
        let running = browser.plugin.manifest.operation?.browser?.attach == nil ? 0 : ScriptsMenu.running(in: browser)
        return Menu {
            if !warned, unsafe, let url {
                // The way back, as long as the certificate is accepted.
                Section("你允許了這個網站的憑證，所以才連得上。") {
                    Button("不再允許", systemImage: "xmark.shield", role: .destructive) {
                        model.certificates.revoke(url, pluginID: browser.plugin.id)
                        model.webProxy.dropConnections(to: url)
                        browser.active?.load(url)
                    }
                }
            }
            if !browser.isSingle {
                Button("新分頁", systemImage: "plus") { browser.open() }
            }
            Button { model.exitPlugin(showDownloads: true) } label: {
                Text("下載列表")
                if browser.capturedCount > 0 { Text("這次加了 \(browser.capturedCount) 個") }
                Image(systemName: "arrow.down.circle")
            }
            if browser.plugin.manifest.operation?.browser?.attach != nil { ScriptsMenu(browser: browser) }
            Section { Button(closeTitle, systemImage: "xmark", action: close) }
        } label: {
            Image(systemName: "list.bullet.below.rectangle").font(.callout.weight(.medium))
                .frame(width: Self.side, height: Self.control).contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if running > 0 {
                        Text("\(running)").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4.5).padding(.vertical, 1).background(.tint, in: Capsule())
                            .offset(x: 0, y: 5)
                    }
                }
        }
        .menuOrder(.fixed)
        // A new menu when a choice changes: an open-again menu kept a row's old icon otherwise
        // (seen for a `context-menu` script, whose toggle reloads nothing).
        .id(browser.scriptsVersion)
        .buttonStyle(.plain)
        .accessibilityLabel("選單")
        .accessibilityValue(running > 0 ? "\(running) 個腳本執行中" : "")
    }
}
