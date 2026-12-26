import SwiftUI
import DMCore
import DMRuntime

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
/// end; the tabs. With nothing to go back to, back is the way out of the browser. A plugin's own
/// buttons (`operation.browser.toolbar`) sit above them. Scrolling down leaves only the host.
struct BrowserBar: View {
    @Environment(AppModel.self) private var model
    @Environment(MobileShell.self) private var shell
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
        url.map { $0.host ?? $0.absoluteString } ?? (browser.isSingle ? browser.plugin.manifest.name : L("Search or enter address"))
    }

    private var addressPill: some View {
        HStack(spacing: 0) {
            menu
            let label = hostLabel
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            if browser.isSingle {
                label.accessibilityElement(children: .combine).accessibilityLabel("Site: \(host)")
            } else {
                Button {
                    address = url?.absoluteString ?? ""
                    withAnimation(.snappy(duration: 0.25)) { editing = true }
                } label: { label }
                .buttonStyle(.plain)
                .accessibilityLabel(unsafe ? L("Not secure, address: \(url?.absoluteString ?? "")") : url.map { L("Address: \($0.absoluteString)") } ?? L("No address"))
            }
            Group {
                if let tab = browser.active, tab.url != nil || warned {
                    Button {
                        if tab.isLoading { tab.page?.perform(.stop) } else if let problem = tab.certificateProblem { tab.load(problem.url) } else { tab.page?.perform(.reload) }
                    } label: {
                        Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise").font(.callout.weight(.medium))
                            .frame(width: Self.side, height: Self.control).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.isLoading ? "Stop" : "Reload")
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
                Label("Not Secure", systemImage: "exclamationmark.triangle.fill")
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
        case "https": Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityLabel("Secure connection")
        case "http": Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityLabel("Not a secure connection")
        case nil: Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
        default: Image(systemName: "globe").foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }

    /// While reading: the host and whether the connection is safe; a tap brings the rest back.
    private var hostPill: some View {
        Button { withAnimation(.snappy(duration: 0.25)) { compact = false } } label: {
            HStack(spacing: 5) {
                if unsafe {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityLabel("Not Secure")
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
        .accessibilityHint("Show Toolbar")
    }

    private var addressEditor: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.footnote).foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search or enter address", text: $address)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onAppear { addressFocused = true }
                    // The whole address is selected, so typing replaces it (user decision 2026-12-23).
                    // SwiftUI can only do this from iOS 18 on.
                    .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { note in
                        guard let field = note.object as? UITextField else { return }
                        // After UIKit has put the cursor where it wants it.
                        DispatchQueue.main.async {
                            field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
                        }
                    }
                    .onChange(of: addressFocused) { _, focused in
                        if !focused { withAnimation(.snappy(duration: 0.25)) { editing = false } }
                    }
                    .onSubmit {
                        browser.go(address)
                        editing = false
                    }
                if !address.isEmpty {
                    Button { address = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).accessibilityLabel("Clear")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: Self.control)
            .floating(in: Capsule())
            circle("xmark", label: L("Cancel")) { withAnimation(.snappy(duration: 0.25)) { editing = false } }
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
            circle("xmark", label: L("Close Pop-up")) { browser.close(popup) }
        } else {
            HStack(spacing: 0) {
                if browser.active?.canGoBack ?? false {
                    arrow("chevron.backward", label: L("Back"), on: true, .back)
                } else {
                    // Nothing to go back to: the way out of the browser (user decision 2026-12-23). Its tabs stay.
                    Button(action: close) { arrowIcon("xmark") }
                        .buttonStyle(.plain)
                        .accessibilityLabel(closeTitle)
                }
                arrow("chevron.forward", label: L("Forward"), on: browser.active?.canGoForward ?? false, .forward)
            }
            .padding(.horizontal, 3)
            .floating(in: Capsule())
        }
    }

    private func arrow(_ icon: String, label: String, on: Bool, _ action: ProgramPageAction) -> some View {
        Button { browser.active?.page?.perform(action) } label: {
            arrowIcon(icon).foregroundStyle(on ? .primary : .tertiary)
        }
        .buttonStyle(.plain)
        .disabled(!on)
        .accessibilityLabel(label)
    }

    private func arrowIcon(_ icon: String) -> some View {
        Image(systemName: icon).font(.body.weight(.medium))
            .frame(width: 38, height: Self.control).contentShape(Rectangle())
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
        .accessibilityLabel("Tabs: \(browser.tabs.count)")
    }

    private var toolbar: [PluginToolbarItem] { browser.plugin.manifest.screen?.browser?.toolbar ?? [] }

    /// The plugin's own buttons, with the numbers its operation logic sets. A single one has room for its name.
    private var pluginButtons: some View {
        HStack(spacing: 0) {
            ForEach(toolbar) { item in
                Button {
                    // A panel opens; a button without one is the operation logic's (`toolbar` event).
                    if item.panel != nil { browser.window.panel = item } else { browser.pressed(item) }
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
        let running = browser.plugin.manifest.screen?.browser?.attach == nil ? 0 : ScriptsMenu.running(in: browser)
        return Menu {
            if !warned, unsafe, let url {
                // The way back, as long as the certificate is accepted.
                Section("You allowed this site's certificate, which is why it connects.") {
                    Button("Stop Allowing", systemImage: "xmark.shield", role: .destructive) {
                        model.certificates.revoke(url, pluginID: browser.plugin.id)
                        model.webProxy.dropConnections(to: url)
                        browser.active?.load(url)
                    }
                }
            }
            if !browser.isSingle {
                Button("New Tab", systemImage: "plus") { browser.open() }
            }
            Button { shell.exitPlugin(showDownloads: true) } label: {
                Text("Download List")
                if browser.capturedCount > 0 { Text("\(browser.capturedCount) added") }
                Image(systemName: "arrow.down.circle")
            }
            if browser.plugin.manifest.screen?.browser?.attach != nil { ScriptsMenu(browser: browser) }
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
        .accessibilityLabel("Menu")
        .accessibilityValue(running > 0 ? "\(running) scripts running" : "")
    }
}
