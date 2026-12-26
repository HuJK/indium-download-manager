import DMCore
import Foundation
import Observation

/// What the plug-ins page and the settings were opened for, and what is unfinished there. There is one of each page,
/// whatever window it is in.
@MainActor
@Observable
final class PageState {
    /// The plugin a market page's install link asked for: the plug-ins page opens the market on it.
    var marketFocus: MarketFocus?
    #if !STORE_BUILD
    /// The Add Source window (Settings > Sources, or a directory page's link).
    var addingSource: AddSourceRequest?
    #endif
    /// What was changed in a plug-in's settings beside their list, and not saved yet; by plug-in.
    var settingsDrafts: [String: [String: JSONValue]] = [:]
}

#if !STORE_BUILD
/// The Add Source window is open; `text` is filled in when a directory's page linked to it.
struct AddSourceRequest: Identifiable {
    let id = UUID()
    var text = ""
}
#endif

/// A page of the settings, where they have two columns.
enum SettingsPage: Hashable {
    case general, firewall, sources, log, about
    case plugin(String)
}

/// What a row in the download list opens.
enum DownloadRoute: Hashable {
    case task(UUID)
    /// A folder in its files.
    case folder(UUID, String)
}
