import SwiftUI
import WebKit
import DMCore

/// The app-drawn browser of a plugin (plan section 1.8): the address bar shows the real host and a
/// lock, the tabs and buttons are the app's; the plugin's toolbar buttons sit next to them.
/// For a plugin whose screen is one website (`isSingle`) the bar only shows the host, and there are no
/// tabs; a window the site opens covers it until it is closed.
struct RichBrowserView: View {
    @Environment(AppModel.self) private var model
    let browser: RichBrowser
    @State private var address = ""
    @State private var showingTabs = false
    /// The address bar shows its text field. Not the focus itself: a focus set while no field is on
    /// screen is dropped, so the field asks for it once it appears.
    @State private var editing = false
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            addressBar
            if let tab = browser.active, tab.isLoading {
                ProgressView(value: tab.progress).progressViewStyle(.linear).frame(height: 2)
            }
            if let tab = browser.active, let failure = tab.failure {
                PageFailureStrip(failure: failure) {
                    tab.load(failure.url)
                } close: {
                    tab.failure = nil
                }
            }
            if let tab = browser.active {
                TabWebView(tab: tab).id(tab.id)
            } else {
                ContentUnavailableView {
                    Label("沒有分頁", systemImage: "square.on.square")
                } actions: {
                    Button("開新分頁") { browser.open() }
                }
                .frame(maxHeight: .infinity)
            }
            bottomBar
        }
        .onAppear {
            browser.isPresented = true
            if browser.tabs.isEmpty { browser.open() } else { browser.active?.wake() }
        }
        .onDisappear { browser.isPresented = false }
        .onChange(of: browser.active?.url) { _, url in
            if !editing { address = url?.absoluteString ?? "" }
        }
        .sheet(isPresented: $showingTabs) {
            TabOverview(browser: browser)
        }
        .sheet(item: Binding(get: { browser.panel }, set: { browser.panel = $0 })) { item in
            ToolbarPanel(plugin: browser.plugin, item: item)
                .presentationDetents([.medium, .large])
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

    // MARK: Address bar

    private var addressBar: some View {
        HStack(spacing: 8) {
            let url = browser.active?.url
            if let popup = browser.popup {
                Button { browser.close(popup) } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel("關閉彈出視窗")
            }
            Image(systemName: url?.scheme == "https" ? "lock.fill" : (url?.scheme == "http" ? "exclamationmark.triangle" : "globe"))
                .foregroundStyle(url?.scheme == "http" ? .orange : .secondary)
                .accessibilityLabel(url?.scheme == "https" ? "安全連線" : "不是安全連線")
            if editing {
                TextField("輸入網址或搜尋", text: $address)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onAppear { addressFocused = true }
                    .onChange(of: addressFocused) { _, focused in
                        if !focused { editing = false }
                    }
                    .onSubmit {
                        browser.go(address)
                        editing = false
                    }
                Button("取消") { editing = false }.font(.callout)
            } else {
                // Not editing: the real host, which a page can't change.
                let host = Text(url?.host ?? (url?.absoluteString ?? (browser.isSingle ? "" : "輸入網址或搜尋")))
                    .lineLimit(1)
                    .foregroundStyle(url == nil ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if browser.isSingle {
                    host.accessibilityLabel("網站：\(url?.host ?? "沒有")")
                } else {
                    Button {
                        address = url?.absoluteString ?? ""
                        editing = true
                    } label: { host }
                    .accessibilityLabel("網址：\(url?.absoluteString ?? "沒有")")
                }
                if let tab = browser.active {
                    Button {
                        if tab.isLoading { tab.webView?.stopLoading() } else { tab.webView?.reload() }
                    } label: {
                        Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                    }
                    .accessibilityLabel(tab.isLoading ? "停止" : "重新載入")
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        HStack {
            Button { browser.active?.webView?.goBack() } label: { Image(systemName: "chevron.backward") }
                .disabled(!(browser.active?.canGoBack ?? false))
                .accessibilityLabel("上一頁")
            Spacer()
            Button { browser.active?.webView?.goForward() } label: { Image(systemName: "chevron.forward") }
                .disabled(!(browser.active?.canGoForward ?? false))
                .accessibilityLabel("下一頁")
            Spacer()
            if browser.plugin.manifest.operation?.browser?.attach != nil {
                ScriptsMenu(browser: browser)
                Spacer()
            }
            ForEach(browser.plugin.manifest.operation?.browser?.toolbar ?? []) { item in
                Button {
                    // A panel opens; a button without one is the operation logic's (`toolbar` event).
                    if item.panel != nil { browser.panel = item } else { browser.pressed(item) }
                } label: {
                    Image(systemName: item.icon ?? "puzzlepiece.extension")
                        .overlay(alignment: .topTrailing) {
                            if let badge = browser.badges[item.id] {
                                Text(badge).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(Capsule().fill(.red)).offset(x: 10, y: -8)
                            }
                        }
                }
                .accessibilityLabel(item.title ?? item.id)
                .accessibilityValue(browser.badges[item.id] ?? "")
                .disabled(item.panel == nil && !browser.hasOperationLogic)
                Spacer()
            }
            if !browser.isSingle {
                Button { showingTabs = true } label: {
                    Image(systemName: "square.on.square")
                        .overlay {
                            Text("\(browser.tabs.count)").font(.system(size: 9, weight: .bold)).offset(x: -2, y: 2)
                        }
                }
                .accessibilityLabel("分頁，\(browser.tabs.count) 個")
                Spacer()
            }
            Button { model.exitPlugin(showDownloads: true) } label: {
                Image(systemName: "arrow.down.circle")
                    .overlay(alignment: .topTrailing) {
                        if browser.capturedCount > 0 {
                            Text("\(browser.capturedCount)")
                                .font(.caption2.bold()).foregroundStyle(.white)
                                .padding(3).background(.red, in: Circle())
                                .offset(x: 8, y: -8)
                        }
                    }
            }
            .accessibilityLabel("下載列表")
        }
        .font(.title3)
        .padding(.horizontal, 28).padding(.vertical, 10)
        .background(.bar)
    }
}

/// Shows the active tab's web view.
private struct TabWebView: UIViewRepresentable {
    let tab: BrowserTab

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        if let webView = tab.wake() { embed(webView, in: container) }
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        if let webView = tab.webView, webView.superview !== container { embed(webView, in: container) }
    }

    private func embed(_ webView: WKWebView, in container: UIView) {
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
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

/// The 「腳本」 menu (plan section 14, 油猴腳本的相容): the script plugins this browser lets run that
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
        let running = here.filter { browser.isOn($0) }.count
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
            Image(systemName: "curlybraces.square")
                .overlay(alignment: .topTrailing) {
                    if running > 0 {
                        Text("\(running)").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Capsule().fill(.blue)).offset(x: 10, y: -8)
                    }
                }
        }
        .menuOrder(.fixed)
        // A new menu when a choice changes: an open-again menu kept a row's old icon otherwise
        // (seen for a `context-menu` script, whose toggle reloads nothing).
        .id(browser.scriptsVersion)
        .accessibilityLabel("腳本")
        .accessibilityValue("\(running) 個執行中")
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
