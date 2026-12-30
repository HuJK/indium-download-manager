import DMLinux
import Foundation
import DMCore
#if HAS_BITTORRENT
import TorrentKit
#endif
#if HAS_ED2K
import Ed2kKit
#endif

/// App Store build vs full build (AltStore PAL and other channels), fixed at compile time (see project.yml).
enum BuildFlavor: String {
    case store
    case full

    #if STORE_BUILD
    static let current = BuildFlavor.store
    #else
    static let current = BuildFlavor.full
    #endif

    /// The name under the icon ("Indium SE" or "Indium", project.yml). The Files app names the app's folder after it.
    static let appName = Bundle.app.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Indium"

    var displayName: String {
        switch self {
        case .store: return Self.appName
        case .full: return L("Full Edition")
        }
    }

    /// Users have a list of update sources of their own (Settings > Sources).
    var canManageSources: Bool { self == .full }

    /// The engines this build has. A part that is linked in brings its own; the rest of the app learns from this what there is.
    static let engines: [EngineDeclaration] = {
        var all = EngineDeclaration.builtins
        #if HAS_BITTORRENT
        all.append(.libtorrent)
        #endif
        #if HAS_ED2K
        all.append(.ed2k)
        #endif
        return all
    }()

    /// BitTorrent (libtorrent) is linked into the full build only (user decision 2026-12-20).
    static var hasBitTorrent: Bool {
        #if HAS_BITTORRENT
        return true
        #else
        return false
        #endif
    }

    /// ed2k (njMule's engine) is linked into the full build only (user decision 2026-12-23).
    static var hasEd2k: Bool {
        #if HAS_ED2K
        return true
        #else
        return false
        #endif
    }

    /// Runtime environments this build can run. The market hides plugins that need others.
    /// Both builds keep the WASM and Linux environments (user, 2026-12-20).
    var supportedEnvs: Set<String> {
        var all: Set<String> = ["js"]
        #if canImport(DMWasm)
        all.insert("wasm")
        #endif
        if LinuxBackend.isAvailable { all.insert("linux") }
        return all
    }

    /// The firewall rules that come first and cannot be removed: one in the App Store build (nothing
    /// goes to ports 5353 and 49152), none in the full build (user decision 2026-12-22).
    var fixedFirewallRules: [FirewallRules.Packet] { self == .store ? [.appStore] : [] }

    static var appVersion: String {
        Bundle.app.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Until it is nil, what is stored and the plug-ins' interface change without a word (docs/architecture.md, "Alpha"). It is no part of
    /// the version, which stores, packages and plug-ins want in numbers. The App Store takes no test versions (guideline 2.2).
    static let stage: String? = current == .store ? nil : "alpha"

    /// The website has it in Chinese and English.
    static var privacyPolicy: URL { URL(string: "https://indium-app.github.io/\(Locale.appLanguages.first?.hasPrefix("zh") == true ? "" : "en/")privacy/")! }

    /// The version as people read it.
    static var versionText: String { [appVersion, stage].compactMap { $0 }.joined(separator: " ") }
}
