import DMCore
import Foundation

/// The settings (App/UI/SettingsView.swift).
@MainActor
extension Bridge {
    /// One of the pages beside the settings' list.
    func settingsPage(_ page: SettingsPage) -> FormPage {
        switch page {
        case .general: general
        case .firewall: FirewallPages(self, .app, get: { self.model.firewall }, set: { self.model.firewall = $0 }).page
        case .sources: sourcesPage()
        case .log: FormPage { [unowned self] in
            Form(L("Log"), bar: [Action(L("Clear"), isEnabled: !model.log.lines.isEmpty) { self.model.log.clear() }]).with { $0.log = log(of: nil) }
        }
        case .about: about
        case .plugin(let id):
            if let plugin = model.plugins.plugin(id) { pluginSettings(plugin) } else { general }
        }
    }

    private func pluginSettings(_ plugin: InstalledPlugin) -> FormPage {
        let state = PluginSettings(plugin, self, isInList: true), page = FormPage { state.form }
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
                    Row.fact(L("Version"), BuildFlavor.versionText)
                    Row.fact(L("Edition"), BuildFlavor.current.displayName)
                    Row.fact(L("Supported Runtimes"), BuildFlavor.current.supportedEnvs.sorted().joined(separator: ", "))
                    Row.button(L("Privacy Policy")) { self.model.platform.open(BuildFlavor.privacyPolicy) }
                    Row.link(L("Open Source Licenses")) { self.places.push(self.licensesPage(self.licenses), on: .settings) }
                }
            }
        }
    }

    /// Of what this app has in it (App/Licenses, and Desktop/App/licenses).
    private var licenses: [License] {
        var items: [License] = [("Indium Download Manager", L("This app - GNU GPL version 3"), "indium")]
        if BuildFlavor.hasBitTorrent {
            items += [("libtorrent", L("BitTorrent engine - BSD 3-Clause"), "libtorrent"), ("Boost", L("C++ libraries used by libtorrent - Boost Software License 1.0"), "boost"),
                      ("OpenSSL", L("Encrypted connections to HTTPS trackers and web seeds - Apache License 2.0"), "openssl"),
                      (L("Mozilla CA Certificates"), L("Root certificates for checking HTTPS certificates - MPL 2.0"), "mozilla-ca")]
        }
        if BuildFlavor.hasEd2k { items.append(("njMule", L("ed2k engine and the Rust libraries it uses - GNU GPL version 3 or later"), "njmule")) }
        items += [("libcurl", L("curl as changed by curl-impersonate, with BoringSSL, nghttp2, Brotli and Zstandard - curl, MIT, Apache License 2.0, BSD"), "curl"),
                  ("QuickJS-ng", L("JavaScript runtime - MIT"), "quickjs-ng")]
        #if canImport(DMMedia)
        items += [("FFmpeg", L("Joining, remuxing and converting media, with LAME, libvpx and Opus - GNU LGPL version 2.1 or later, BSD"), "ffmpeg"), ("dav1d, OpenH264, Kvazaar, zlib", "BSD, zlib License", "codecs")]
        #endif
        if BuildFlavor.current.supportedEnvs.contains("wasm") { items.append(("Wasmtime", L("WASM runtime, with rustls, Tokio and the Rust libraries they use - Apache License 2.0, MIT, BSD, ISC"), "wasmtime")) }
        #if os(Windows)
        // (Windows/scripts/licenses.py)
        items.append(("Rust", "Apache License 2.0, MIT", "rust-windows"))
        #if HAS_WEB
        items.append(("WebView2", "BSD 3-Clause", "webview2"))
        #endif
        items += [("mingw-w64, GCC, LLVM", "MIT, BSD, GNU GPL version 3 with the GCC Runtime Library Exception, Apache License 2.0", "mingw"),
                  ("Microsoft Visual C++ Runtime", "Microsoft Software License Terms", "vcruntime")]
        #endif
        if BuildFlavor.current.supportedEnvs.contains("linux") { items.append((L("iSH (ish-arm64 fork)"), L("Emulator and system call layer of the Linux runtime - GNU GPL version 3 + LICENSE.IOS"), "ish")) }
        #if arch(x86_64)
        if BuildFlavor.current.supportedEnvs.contains("linux") { items.append(("dynarmic", "0BSD, MIT, BSD", "dynarmic")) }
        #endif
        items += [("Lucide", "ISC License", "lucide"), ("Inter", "SIL Open Font License 1.1", "inter"),
                  ("Swift, Kotlin, Compose Multiplatform", "Apache License 2.0", "apache"), ("Skia", "BSD 3-Clause, MIT, FreeType License", "skia"), ("ICU, libxml2", "Unicode License, MIT", "foundation"), ("compose-macos-26-ui, Nucleus", "MIT License", "mit"), ("OpenJDK", "GNU GPL version 2, with the Classpath Exception", "openjdk")]
        #if os(Linux)
        // An AppImage has them in it (LinuxApp/scripts/licenses.py).
        if let file = licenseText("system"), FileManager.default.fileExists(atPath: file.path) { items.append(("WebKitGTK, GStreamer, GTK", "GNU LGPL, GNU GPL, BSD, MIT", "system")) }
        #endif
        return items
    }
}
