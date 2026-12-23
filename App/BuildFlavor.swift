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

    /// Users have a list of update sources of their own (設定 → 更新源).
    var canManageSources: Bool { self == .full }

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

    /// The firewall rules that come first and cannot be removed: one in the App Store build (nothing
    /// goes to ports 5353 and 49152), none in the full build (user decision 2026-12-22).
    var fixedFirewallRules: [FirewallRules.Packet] { self == .store ? [.appStore] : [] }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}
