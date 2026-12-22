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

    var displayName: String {
        switch self {
        case .store: return "App Store 版"
        case .full: return "完整版"
        }
    }

    /// Users may add and remove markets.
    var canManageMarkets: Bool { self == .full }
    /// Plugins may be installed from a local folder (developer mode).
    var canInstallLocalPlugins: Bool { self == .full }

    /// BitTorrent (libtorrent) is linked into the full build only (user decision 2026-12-20).
    static var hasBitTorrent: Bool {
        #if HAS_BITTORRENT
        return true
        #else
        return false
        #endif
    }

    static let bitTorrentUnavailable = UserFacingError("App Store 版不支援 BitTorrent，請用完整版")

    /// Runtime environments this build can run. The market hides plugins that need others.
    /// Both builds keep the WASM and Linux environments (user, 2026-12-20).
    var supportedEnvs: Set<String> { ["js", "wasm", "linux"] }

    /// The Linux environment's mDNS rule (`dstport 5353 drop`) is fixed in the App Store build; the
    /// full build's global firewall may lift it (user decision, plan section 13).
    var canLiftMDNSRule: Bool { self == .full }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}
