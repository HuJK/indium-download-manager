import SwiftUI
import DMCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            List {
                DownloadSettings()
                Section {
                    #if !STORE_BUILD
                    NavigationLink("Sources") { SourcesView() }
                    #endif
                    PluginListSettings()
                } header: {
                    Text("Plug-ins")
                }
                Section {
                    NavigationLink("Firewall||settings") { AppFirewallView() }
                }
                Section("About") {
                    AboutRows()
                    NavigationLink("Log") { AppLogView() }
                    NavigationLink("Open Source Licenses") { LicensesView() }
                }
            }
            .navigationTitle("Settings")
            #if !STORE_BUILD
            .addsSource()
            #endif
        }
    }
}

/// How much is downloaded at a time, and where the progress is shown.
struct DownloadSettings: View {
    @Environment(AppModel.self) private var model
    #if STORE_BUILD
    /// The choice that is not unlocked yet: the purchase window is about it.
    @State private var buying: PurchaseNeed?
    #endif

    var body: some View {
        Section {
            Picker("Simultaneous Downloads", selection: Binding(get: { model.concurrentDownloads }, set: { choose(concurrent: $0) })) {
                ForEach([1, 2, 3, 5, 8, 10, 0], id: \.self) { concurrentOption($0) }
            }
            #if STORE_BUILD
            .sheet(item: $buying) { need in
                PurchaseView(need: need) {
                    if case .concurrent(let count) = need { model.maxConcurrent = count }
                }
                .environment(model)
            }
            #endif
            Picker("Simultaneous Files per Task", selection: Binding(get: { model.filesPerTask }, set: { model.filesPerTask = $0 })) {
                ForEach([16, 32, 64, 128, 0], id: \.self) { Text($0 == 0 ? L("Unlimited") : "\($0)").tag($0) }
            }
        } header: {
            Text("Downloads")
        }
        Section("Show Download Progress") {
            Toggle("Live Activities", isOn: Binding(get: { model.liveActivityEnabled }, set: { model.liveActivityEnabled = $0 }))
            Toggle("PiP Progress", isOn: Binding(get: { model.downloadsWindow.opensByItself }, set: { model.downloadsWindow.opensByItself = $0 }))
                .disabled(!DownloadsWindow.isSupported)
        }
    }

    /// What is not unlocked opens the purchase window; the setting stays as it is unless it is bought.
    private func choose(concurrent count: Int) {
        #if STORE_BUILD
        guard model.allowance.allows(concurrent: count) else { return buying = .concurrent(count) }
        #endif
        model.maxConcurrent = count
    }

    @ViewBuilder
    private func concurrentOption(_ count: Int) -> some View {
        let title = count == 0 ? L("Unlimited") : "\(count)"
        if model.allowance.allows(concurrent: count) {
            Text(title).tag(count)
        } else {
            Label(title, systemImage: "lock.fill").accessibilityLabel(L("\(title), needs unlocking")).tag(count)
        }
    }
}

struct PluginListSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Toggle("Search Uninstalled Plug-ins", isOn: Binding(get: { model.searchesUninstalled }, set: { model.searchesUninstalled = $0 }))
        Toggle("Show Uninstalled Plug-ins", isOn: Binding(get: { model.showsUninstalled }, set: { model.showsUninstalled = $0 }))
    }
}

struct AppFirewallView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        FirewallView(owner: .app, rules: Binding(get: { model.firewall }, set: { model.firewall = $0 }))
    }
}

struct AboutRows: View {
    var body: some View {
        LabeledContent("Version", value: BuildFlavor.appVersion)
        LabeledContent("Edition", value: BuildFlavor.current.displayName)
        LabeledContent("Supported Runtimes", value: BuildFlavor.current.supportedEnvs.sorted().joined(separator: ", "))
    }
}

#if !STORE_BUILD
extension View {
    /// The Add Source window, when `AppModel.addingSource` asks for it.
    func addsSource() -> some View { modifier(AddSourceSheet()) }
}

private struct AddSourceSheet: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var model = model
        content.sheet(item: $model.addingSource) { AddSourceView(request: $0) }
    }
}
#endif

/// The app's own licence and the notices of the third-party code shipped in this build (texts in App/Licenses).
struct LicensesView: View {
    private static var items: [(name: String, summary: String, file: String)] {
        var items: [(name: String, summary: String, file: String)] = [
            ("Indium Download Manager", L("This app - GNU GPL version 3"), "indium"),
        ]
        if BuildFlavor.hasBitTorrent {
            items += [
                ("libtorrent", L("BitTorrent engine - BSD 3-Clause"), "libtorrent"),
                ("Boost", L("C++ libraries used by libtorrent - Boost Software License 1.0"), "boost"),
                ("OpenSSL", L("Encrypted connections to HTTPS trackers and web seeds - Apache License 2.0"), "openssl"),
                (L("Mozilla CA Certificates"), L("Root certificates for checking HTTPS certificates - MPL 2.0"), "mozilla-ca"),
            ]
        }
        if BuildFlavor.hasEd2k {
            items.append(("njMule", L("ed2k engine and the Rust libraries it uses - GNU GPL version 3 or later"), "njmule"))
        }
        items.append(("FFmpeg", L("Joining, remuxing and converting media, with LAME, libvpx and Opus - GNU LGPL version 2.1 or later, BSD"), "ffmpeg"))
        items.append(("libcurl", L("curl as changed by curl-impersonate, with BoringSSL, nghttp2, Brotli and Zstandard - curl, MIT, Apache License 2.0, BSD"), "curl"))
        items.append(("QuickJS-ng", L("JavaScript runtime - MIT"), "quickjs-ng"))
        items.append(("Wasmtime", L("WASM runtime, with rustls, Tokio and the Rust libraries they use - Apache License 2.0, MIT, BSD, ISC"), "wasmtime"))
        items.append((L("iSH (ish-arm64 fork)"), L("Emulator and system call layer of the Linux runtime - GNU GPL version 3 + LICENSE.IOS"), "ish"))
        return items
    }

    var body: some View {
        List(Self.items, id: \.file) { item in
            NavigationLink {
                ScrollView {
                    Text(Self.text(item.file))
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle(item.name)
            } label: {
                VStack(alignment: .leading) {
                    Text(item.name)
                    Text(item.summary).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Open Source Licenses")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static func text(_ file: String) -> String {
        guard let url = Bundle.main.url(forResource: file, withExtension: "txt", subdirectory: "Licenses"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return L("(license text not found)") }
        return text
    }
}
