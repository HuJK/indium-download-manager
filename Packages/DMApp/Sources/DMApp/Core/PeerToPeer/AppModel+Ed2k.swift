import Foundation
import DMCore
#if HAS_ED2K
import Ed2kKit
#endif

// ed2k (njMule's engine) is in the full build only (HAS_ED2K, see project.yml).
#if HAS_ED2K
extension AppModel {
    static func ed2kSettings(_ plugins: PluginRegistry) -> Ed2kSettings { Ed2kSettings(settings: plugins.settingValues(for: EngineRef.ed2k.id)) }

    /// The user's rules for ed2k as a whole (Firewall settings of `builtin/ed2k`).
    static func applyEd2kFirewall(_ plugins: PluginRegistry) { Ed2kEngine.apply(plugins.plugin(EngineRef.ed2k.id)?.firewall ?? FirewallRules()) }

    /// How the engine is connected, for a task's page; nil while it does not run.
    var ed2kConnection: String? { ed2kEngine.connection.map { $0.isEmpty ? L("Connecting...") : $0 } }
}
#else
extension AppModel {
    var ed2kConnection: String? { nil }
}
#endif
