import DMCore
import SwiftUI

/// A toolbar button's panel: a page of the plugin (`ext://`), rising from the bottom.
struct ToolbarPanel: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin
    let item: PluginToolbarItem

    var body: some View {
        NavigationStack {
            PluginWebView(plugin: plugin, entry: item.panel ?? "index.html")
                .navigationTitle(item.title ?? plugin.manifest.name)
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// The "Userscripts" part of the browser's menu (plan section 14, userscript compatibility): the script plugins this browser lets run that
/// fit the page, each with a tick. Loading by itself (`auto`) starts ticked; the user's choice is kept
/// per browser.
struct ScriptsMenu: View {
    @Environment(AppModel.self) private var model
    let browser: RichBrowser

    var body: some View {
        let _ = browser.scriptsVersion
        let all = browser.attachableScripts
        let url = browser.active?.pageURL
        let here = url.map { u in all.filter { $0.applies(to: u) } } ?? []
        Menu {
            if here.isEmpty {
                Text(all.isEmpty ? "No scripts that this browser accepts are installed" : "No scripts for this page")
            } else {
                Section("Scripts for This Page") {
                    ForEach(here) { script in
                        // A Toggle with a second line draws no tick in a menu (iOS 26), so the state is the icon.
                        let on = browser.isOn(script)
                        Button { browser.setScript(script, on: !on) } label: {
                            Text(script.plugin.manifest.name)
                            Text(note(script))
                            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        }
                        .accessibilityValue(on ? "Checked" : "Not Checked")
                    }
                }
                // `@run-at context-menu`: on scripts that run when chosen here (Tampermonkey 5.6 too).
                let onDemand = here.filter { browser.isOn($0) && Self.isMenuScript($0) }
                if !onDemand.isEmpty {
                    Section("Run on This Page") {
                        ForEach(onDemand) { script in
                            Button { browser.runMenuScript(script) } label: {
                                Label(script.plugin.manifest.name, systemImage: "play")
                            }
                        }
                    }
                }
                // What the running scripts registered (`GM_registerMenuCommand`).
                ForEach(here.filter { browser.isOn($0) }) { script in
                    let commands = model.userscripts.menuCommands(script: script.id, in: browser.active?.page)
                    if !commands.isEmpty {
                        Section(script.plugin.manifest.name) {
                            ForEach(commands) { command in
                                Button { model.userscripts.run(command) } label: {
                                    Text(command.caption)
                                    if let title = command.title { Text(title) }
                                }
                            }
                        }
                    }
                }
            }
            if all.count > here.count {
                Text("\(all.count - here.count) other scripts aren't for this page")
            }
        } label: {
            Label("Userscripts", systemImage: "curlybraces")
        }
        .menuOrder(.fixed)
    }

    /// How many scripts run on the page now.
    static func running(in browser: RichBrowser) -> Int {
        let _ = browser.scriptsVersion
        guard let url = browser.active?.pageURL else { return 0 }
        return browser.attachableScripts.filter { $0.applies(to: url) && browser.isOn($0) }.count
    }

    private func note(_ script: AttachableScript) -> String {
        if script.revoked, let warning = model.markets.revocationMessage(script.plugin) { return warning }
        if Self.isMenuScript(script) { return L("Once checked, you can run it from this menu") }
        return script.mode == .auto ? L("Loads automatically") : L("Loads when checked")
    }

    static func isMenuScript(_ script: AttachableScript) -> Bool {
        script.plugin.manifest.attachedScripts.contains { $0.runAt == "menu" }
    }
}
