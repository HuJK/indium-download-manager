import DMCore
import Foundation

/// The settings (App/UI/SettingsView.swift).
@MainActor
extension Bridge {
    func settingsTab() -> FormPage {
        FormPage { [unowned self] in
            func counts(_ all: [Int]) -> [(Int, String)] { all.map { ($0, $0 == 0 ? L("Unlimited") : "\($0)") } }
            return Form(L("Settings")) {
                Group(L("Downloads")) {
                    Row.pick(L("Simultaneous Downloads"), counts([1, 2, 3, 5, 8, 10, 0]), model.concurrentDownloads) { self.model.maxConcurrent = $0 }
                    Row.pick(L("Simultaneous Files per Task"), counts([16, 32, 64, 128, 0]), model.filesPerTask) { self.model.filesPerTask = $0 }
                }
                Group(L("Plug-ins")) {
                    Row.link(L("Sources")) { self.places.push(self.sourcesPage(), on: .settings) }
                    Row.toggle(L("Search Uninstalled Plug-ins"), model.searchesUninstalled) { self.model.searchesUninstalled = $0 }
                    Row.toggle(L("Show Uninstalled Plug-ins"), model.showsUninstalled) { self.model.showsUninstalled = $0 }
                }
                Group {
                    Row.link(L("Firewall||settings")) { self.places.push(FirewallPages(self, .app, get: { self.model.firewall }, set: { self.model.firewall = $0 }).page, on: .settings) }
                }
                Group(L("About")) {
                    Row.fact(L("Version"), BuildFlavor.versionText)
                    Row.fact(L("Edition"), BuildFlavor.current.displayName)
                    Row.fact(L("Supported Runtimes"), BuildFlavor.current.supportedEnvs.sorted().joined(separator: ", "))
                    Row.link(L("Log")) { self.places.push(FormPage { Form(L("Log")).with { $0.log = self.log(of: nil) } }, on: .settings) }
                    Row.button(L("Privacy Policy")) { self.model.platform.open(BuildFlavor.privacyPolicy) }
                    Row.link(L("Open Source Licenses")) { self.places.push(self.licensesPage(self.licenses), on: .settings) }
                }
            }
        }
    }

    /// Of what this app has in it (App/Licenses, and licenses/ of the Android app).
    private var licenses: [License] {
        var items: [License] = [("Indium Download Manager", L("This app - GNU GPL version 3"), "indium")]
        if BuildFlavor.hasBitTorrent {
            items += [("libtorrent", L("BitTorrent engine - BSD 3-Clause"), "libtorrent"), ("Boost", L("C++ libraries used by libtorrent - Boost Software License 1.0"), "boost"),
                      ("OpenSSL", L("Encrypted connections to HTTPS trackers and web seeds - Apache License 2.0"), "openssl")]
        }
        if BuildFlavor.hasEd2k { items.append(("njMule", L("ed2k engine and the Rust libraries it uses - GNU GPL version 3 or later"), "njmule")) }
        items += [("FFmpeg", L("Joining, remuxing and converting media, with LAME, libvpx and Opus - GNU LGPL version 2.1 or later, BSD"), "ffmpeg-android"),
                  ("libcurl", L("curl as changed by curl-impersonate, with BoringSSL, nghttp2, Brotli and Zstandard - curl, MIT, Apache License 2.0, BSD"), "curl"),
                  ("QuickJS-ng", L("JavaScript runtime - MIT"), "quickjs-ng"),
                  ("Wasmtime", L("WASM runtime, with rustls, Tokio and the Rust libraries they use - Apache License 2.0, MIT, BSD, ISC"), "wasmtime"), ("Rust", "MIT, Apache License 2.0, ISC", "rust-android"),
                  ("Lucide", "ISC License", "lucide"),
                  (L("iSH (ish-arm64 fork)"), L("Emulator and system call layer of the Linux runtime - GNU GPL version 3 + LICENSE.IOS"), "ish"),
                  ("Swift, AndroidX, Compose Multiplatform, Compose-HIG, Backdrop", "Apache License 2.0", "apache"),
                  ("ICU, libxml2, zlib", "Unicode License, MIT, zlib", "foundation")]
        return items
    }
}
