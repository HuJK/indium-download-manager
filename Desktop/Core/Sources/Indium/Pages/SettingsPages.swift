import DMCore
import DMMarket
import Foundation
import Observation

/// The settings (App/UI/SettingsView.swift, SourcesView.swift).
@MainActor
extension Bridge {
    /// One of the pages beside the settings' list.
    func settingsPage(_ page: SettingsPage) -> FormPage {
        switch page {
        case .general: general
        case .firewall: FirewallPages(self, .app, get: { self.model.firewall }, set: { self.model.firewall = $0 }).page
        case .sources: sources
        case .log: FormPage { [unowned self] in
            Form(L("Log"), bar: [Action(L("Clear"), isEnabled: !model.log.lines.isEmpty) { self.model.log.clear() }]).with { $0.log = "" }
        }
        case .about: about
        case .plugin(let id):
            if let plugin = model.plugins.plugin(id) { pluginSettings(plugin) } else { general }
        }
    }

    private func pluginSettings(_ plugin: InstalledPlugin) -> FormPage {
        let state = PluginSettings(plugin, self), page = FormPage { state.form }
        state.page = page
        return page
    }

    private var general: FormPage {
        FormPage { [unowned self] in
            func counts(_ all: [Int]) -> [(Int, String)] { all.map { ($0, $0 == 0 ? L("Unlimited") : "\($0)") } }
            return Form(L("General")) {
                Group(L("Downloads")) {
                    Row.pick(L("Simultaneous Downloads"), counts([1, 2, 3, 5, 8, 10, 0]), model.concurrentDownloads) { self.model.maxConcurrent = $0 }
                    Row.pick(L("Simultaneous Files per Task"), counts([16, 32, 64, 128, 0]), model.filesPerTask) { self.model.filesPerTask = $0 }
                }
                Group(L("Plug-ins")) {
                    Row.toggle(L("Search Uninstalled Plug-ins"), model.searchesUninstalled) { self.model.searchesUninstalled = $0 }
                    Row.toggle(L("Show Uninstalled Plug-ins"), model.showsUninstalled) { self.model.showsUninstalled = $0 }
                }
            }
        }
    }

    private var about: FormPage {
        FormPage { [unowned self] in
            Form(L("About")) {
                Group {
                    Row.fact(L("Version"), BuildFlavor.appVersion)
                    Row.fact(L("Edition"), BuildFlavor.current.displayName)
                    Row.fact(L("Supported Runtimes"), BuildFlavor.current.supportedEnvs.sorted().joined(separator: ", "))
                    Row.link(L("Open Source Licenses")) { self.places.push(self.licenses, on: .settings) }
                }
            }
        }
    }

    /// Of what this app has in it (App/Licenses, and Desktop/App/licenses).
    private var licenses: FormPage {
        var items = [("Indium Download Manager", L("This app - GNU GPL version 3"), "indium")]
        if BuildFlavor.hasBitTorrent {
            items += [("libtorrent", L("BitTorrent engine - BSD 3-Clause"), "libtorrent"), ("Boost", L("C++ libraries used by libtorrent - Boost Software License 1.0"), "boost"),
                      ("OpenSSL", L("Encrypted connections to HTTPS trackers and web seeds - Apache License 2.0"), "openssl"),
                      (L("Mozilla CA Certificates"), L("Root certificates for checking HTTPS certificates - MPL 2.0"), "mozilla-ca")]
        }
        if BuildFlavor.hasEd2k { items.append(("njMule", L("ed2k engine and the Rust libraries it uses - GNU GPL version 3 or later"), "njmule")) }
        items += [("libcurl", L("curl as changed by curl-impersonate, with BoringSSL, nghttp2, Brotli and Zstandard - curl, MIT, Apache License 2.0, BSD"), "curl"),
                  ("QuickJS-ng", L("JavaScript runtime - MIT"), "quickjs-ng")]
        #if canImport(DMMedia)
        items += [("FFmpeg", L("Joining, remuxing and converting media, with LAME, libvpx and Opus - GNU LGPL version 2.1 or later, BSD"), "ffmpeg"), ("dav1d, OpenH264, Kvazaar, libxml2, zlib", "BSD, MIT, zlib License", "codecs")]
        #endif
        if BuildFlavor.current.supportedEnvs.contains("wasm") { items.append(("Wasmtime", L("WASM runtime, with rustls, Tokio and the Rust libraries they use - Apache License 2.0, MIT, BSD, ISC"), "wasmtime")) }
        #if os(Windows)
        // (Windows/scripts/licenses.py)
        items.append(("Rust", "Apache License 2.0, MIT", "rust-windows"))
        #if HAS_WEB
        items.append(("WebView2", "BSD 3-Clause", "webview2"))
        #endif
        #endif
        if BuildFlavor.current.supportedEnvs.contains("linux") { items.append((L("iSH (ish-arm64 fork)"), L("Emulator and system call layer of the Linux runtime - GNU GPL version 3 + LICENSE.IOS"), "ish")) }
        items += [("Lucide", "ISC License", "lucide"), ("Inter", "SIL Open Font License 1.1", "inter"),
                  ("Swift, Kotlin, Compose Multiplatform", "Apache License 2.0", "apache"), ("compose-macos-26-ui, Nucleus", "MIT License", "mit"), ("OpenJDK", "GNU GPL version 2, with the Classpath Exception", "openjdk")]
        return FormPage {
            Form(L("Open Source Licenses")) {
                Group {
                    items.map { name, summary, file in
                        Row.link(name, detail: summary) {
                            let path = Bundle.app.url(forResource: file, withExtension: "txt", subdirectory: "Licenses")?.nativePath
                            self.places.push(FormPage { Form(name).with { $0.file = path ?? "" } }, on: .settings)
                        }
                    }
                }
            }
        }
    }

    // MARK: Sources

    private var sources: FormPage {
        Task { await model.markets.refresh() }
        return FormPage { [unowned self] in
            let sources = model.markets.sources
            var list = Group(note: L("For plug-ins of the same name, the source higher in the list is used.")) {
                sources.map { source in
                    Row.card(source.name, key: source.id, detail: source.indexURL?.absoluteString ?? L("From a folder or .user.js; not reviewed")) { self.openSource(source.id) }.with {
                        $0.isPale = !source.isEnabled
                        if source.isEnabled, let error = model.markets.errors[source.id] { $0.more = [error] }
                        $0.switch = (L("Enable \"\(source.name)\""), source.isEnabled, { self.model.markets.setEnabled(source, $0) })
                    }.deletes(L("Delete"), asks: removal(of: source)) { self.model.markets.remove(source) }
                }
                if sources.isEmpty { Row.note(L("There are no sources, so plug-ins can't be installed or updated. Tap + at the top right to add one.")) }
            }
            list.moves = (sources.count, { from, to in
                var ids = sources.map(\.id)
                ids.shift(from, to)
                self.model.markets.reorder(ids)
            })
            return Form(L("Sources"), bar: [Action(L("Add Source"), "plus") { self.shell.pages.addingSource = AddSourceRequest() }]) { list }.with { $0.isList = true }
        }
    }

    private func removal(of source: UpdateSource) -> Action.Confirm {
        let count = model.plugins.plugins.filter { $0.namespace == source.id }.count
        return .init(title: L("Delete \"\(source.name)\"?"), message: count == 0 ? L("You can add it back later.")
            : L("\(count: count) plug-ins installed from it become \"Delisted\": they still work but can't be installed again or updated. Adding the source back restores them."), button: L("Delete"))
    }

    private func openSource(_ id: String) {
        var page: FormPage!
        page = FormPage { [unowned self] in
            guard let source = model.markets.sources.first(where: { $0.id == id }) else { return Form("") }
            let index = model.markets.indexes[id], installed = model.plugins.plugins.filter { $0.namespace == id }, error = model.markets.errors[id]
            return Form(source.name) {
                Group(note: source.isUnsigned ? L("Nobody has reviewed these plug-ins; install only what you trust.") : error, isBad: !source.isUnsigned) {
                    Row.toggle(L("Enabled"), source.isEnabled) { self.model.markets.setEnabled(source, $0) }
                    if let url = source.indexURL {
                        Row.card(L("Address"), detail: url.absoluteString)
                        Row.card(L("Public Key Fingerprint"), detail: source.market?.keyFingerprint ?? L("Invalid")).with { $0.isCode = true }
                    }
                    if let index {
                        Row.fact(L("Plug-ins"), "\(index.installablePlugins.count)")
                        Row.fact(L("List Updated"), index.generatedAt.shown(.abbreviated, .shortened))
                    }
                }
                Group(L("Plug-ins Installed from Here")) { installed.map { Row.fact($0.manifest.name, $0.manifest.version) } }
                Group { Row.button(L("Delete Source"), isDangerous: true, confirm: removal(of: source)) {
                    self.places.close(page.id)
                    self.model.markets.remove(source)
                } }
            }
        }
        places.push(page, on: .settings)
    }

    func addSource(_ request: AddSourceRequest) {
        let state = SourceSearch(model)
        let page = FormPage(gone: { [shell] in if shell.pages.addingSource?.id == request.id { shell.pages.addingSource = nil } }) { state.form }
        state.close = { [places] in places.close(page.id) }
        places.open(page, .sheet(.settings))
        if !request.text.isEmpty { state.begin(SourceAddress(request.text)?.text ?? request.text) }
    }
}

/// One line to paste. The app looks what is there and checks the signature; the user compares the key's fingerprint and adds it.
@MainActor
@Observable
private final class SourceSearch {
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored var close: () -> Void = {}
    private var text = ""
    private var key = ""
    private var needsKey = false
    private var looking = false
    private var found: [(source: UpdateSource, plugins: Int)] = []
    private var failure: String?

    init(_ model: AppModel) { self.model = model }

    var form: Form {
        Form(L("Add Source"), leading: Action(L("Close")) { self.close() }) {
            Group(L("Default Sources")) { model.markets.missingPresets.map { preset in Row.card(preset.name, key: preset.id, buttons: [Action(L("Add Back")) { self.add(preset) }]) } }
            Group(L("Address"), note: failure ?? L("Paste the address of a plug-in directory, or of its list (.json)."), isBad: failure != nil) {
                Row.field(nil, text, hint: "https://...", key: "address", lines: 0, keyboard: "url") {
                    (self.text, self.found, self.needsKey, self.failure) = ($0, [], false, nil)
                }
                if needsKey { Row.field(nil, key, hint: L("Public Key (base64)"), key: "key", lines: 0, isCode: true) { self.key = $0 } }
                if looking { Row.note(L("Reading...")) } else { Row.button(L("Find"), isEnabled: address != nil) { self.look() } }
            }
            found.map { item in
                Group(note: L("Compare this with the fingerprint its operator publishes. Plug-ins are reviewed by the operator of this source, not by Indium.")) {
                    Row.fact(L("Name"), item.source.name)
                    Row.fact(L("Plug-ins"), "\(item.plugins)")
                    Row.card(L("Public Key Fingerprint"), detail: item.source.market?.keyFingerprint ?? L("Invalid")).with { $0.isCode = true }
                    Row.button(L("Add This Source")) { self.add(item.source) }
                }
            }
        }
    }

    func begin(_ text: String) {
        self.text = text
        look()
    }

    private var address: SourceAddress? {
        guard var address = SourceAddress(text) else { return nil }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if needsKey, !key.isEmpty {
            guard MarketSource.fingerprint(ofPublicKey: key) != nil else { return nil }
            address.publicKey = key
        }
        return address
    }

    private func look() {
        guard let address, !looking else { return }
        (looking, failure) = (true, nil)
        Task {
            do { found = try await model.markets.find(address) } catch {
                if error as? SourceAddressError == .keyNeeded { needsKey = true }
                failure = error.marketText
            }
            looking = false
        }
    }

    private func add(_ source: UpdateSource) {
        Task {
            do {
                try await model.markets.add(source)
                // A site may have several lists: the window stays for the others.
                found.removeAll { $0.source.id == source.id }
                if found.isEmpty {
                    model.showBanner(L("Source added: \(source.name)"))
                    close()
                }
            } catch { failure = error.localizedDescription }
        }
    }
}
