import Foundation
import DMCore
#if HAS_BITTORRENT
import TorrentKit
#endif

// BitTorrent is in the full build only (HAS_BITTORRENT, see project.yml).

#if HAS_BITTORRENT
extension AppModel {
    /// The engine options the settings of the built-in plugin `builtin/libtorrent` make.
    static func torrentOptions(_ plugins: PluginRegistry) -> TorrentEngine.Options {
        TorrentEngine.Options(settings: plugins.settingValues(for: EngineRef.libtorrent.id))
    }

    /// The user's rules for BitTorrent as a whole (Firewall settings of `builtin/libtorrent`).
    static func applyTorrentFirewall(_ plugins: PluginRegistry) {
        TorrentSession.apply(plugins.plugin(EngineRef.libtorrent.id)?.firewall ?? FirewallRules())
    }

    /// The user changed a setting of `builtin/libtorrent`. Number fields report every keystroke,
    /// so the engine gets the values once typing pauses (a port is not re-opened per digit).
    func torrentSettingsChanged() {
        torrentSettingsTask?.cancel()
        torrentSettingsTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self else { return }
            self.torrentEngine?.apply(Self.torrentOptions(self.plugins))
        }
    }
}
#endif
