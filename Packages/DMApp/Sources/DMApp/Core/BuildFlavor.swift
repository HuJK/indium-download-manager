import DMLinux
import Foundation
import DMCore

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

    /// BitTorrent (libtorrent) is linked into the full build only (user decision 2026-12-20).
    static var hasBitTorrent: Bool {
        #if HAS_BITTORRENT
        return true
        #else
        return false
        #endif
    }

    static let bitTorrentUnavailable = UserFacingError(L("Indium SE doesn't support BitTorrent. Use the full edition"))

    /// ed2k (njMule's engine) is linked into the full build only (user decision 2026-12-23).
    static var hasEd2k: Bool {
        #if HAS_ED2K
        return true
        #else
        return false
        #endif
    }

    static let ed2kUnavailable = UserFacingError(L("Indium SE doesn't support ed2k. Use the full edition"))

    /// Why this build cannot take a link; nil: nothing speaks against it.
    static func refusal(of url: URL) -> UserFacingError? {
        url.scheme?.lowercased() == Ed2kLink.scheme && !hasEd2k ? ed2kUnavailable : nil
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
}
