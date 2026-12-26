import DMCore
import DMRuntime
import DMWeb
import SwiftUI

/// The plugin's web UI: its own data store, files served from its own folder, navigation locked to it.
struct PluginWebView: View {
    let plugin: InstalledPlugin
    /// The page to show; the main page when nil.
    var entry: String?
    /// The page asks the user this (`indium.prompt.page`): it has `indiumPrompt`.
    var question: ProgramQuestion?
    @Environment(AppModel.self) private var model
    @State private var page: PluginPage?

    var body: some View {
        ZStack { if let page { WebViewHolder(page: page.page) { page.close() } } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { if page == nil { page = PluginPage(plugin, model: model, entry: entry, question: question) } }
    }
}
