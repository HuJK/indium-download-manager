import SwiftUI
import DMCore

/// The app's standard settings page for a plugin (plan section 6): its declared `settings` fields,
/// the on/off switch, what it may do, and its log.
struct PluginSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    private let opened: InstalledPlugin
    /// Beside the list of the settings (WideSettings), not a window of its own.
    private let column: Column?
    @State private var ownDraft: [String: JSONValue] = [:]
    /// Why that could not be saved.
    @State private var failure: String?
    @State private var login: LoginRequest?
    @State private var removing: InstalledPlugin?
    @State private var folders: [PickedFolders.Folder] = []
    @State private var deletion: Deletion?
    #if !STORE_BUILD
    /// A newer side-loaded version that asks for more, open for review (here: a sheet inside the form is lost).
    @State private var reviewing: UserscriptInstallRequest?
    #endif

    struct Column {
        /// Kept outside: it is still there when the user comes back from another page of the settings.
        let draft: Binding<[String: JSONValue]>
        /// Shows the page anew: the fields keep what was typed.
        let reset: () -> Void
    }

    init(plugin: InstalledPlugin, column: Column? = nil) { (opened, self.column) = (plugin, column) }

    /// As it is now: it may be updated while this is open.
    private var plugin: InstalledPlugin { model.plugins.plugin(opened.id) ?? opened }

    /// What the user changed and has not saved: "Save" keeps it, and tells the plugin (architecture, the plugin's areas).
    private var draft: [String: JSONValue] {
        get { column?.draft.wrappedValue ?? ownDraft }
        nonmutating set { if let column { column.draft.wrappedValue = newValue } else { ownDraft = newValue } }
    }

    private func close() {
        draft = [:]
        if let column { column.reset() } else { dismiss() }
    }

    var body: some View {
        NavigationStack {
            GroupedForm {
                if let failure { Section { Text(failure).foregroundStyle(.red) } }
                if let warning = model.markets.revocationMessage(plugin) {
                    Section {
                        Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    } footer: {
                        Text("This version can't be installed any more; one already installed still works.")
                    }
                }
                if model.plugins.isIncompatible(plugin.id) {
                    Section { Label("Not supported by this version", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                }
                if !plugin.builtin {
                    Section {
                        Toggle("Enabled", isOn: Binding(get: { model.plugins.isEnabled(plugin.id) },
                                                     set: { model.setEnabled(plugin, $0) }))
                    }
                }
                let missing = model.plugins.missingSettings(for: plugin.id)
                let logins = model.accountsNeedingLogin(plugin)
                if !missing.isEmpty || !logins.isEmpty {
                    Section {
                        if !missing.isEmpty {
                            Label("Still to fill in: \(missing.map(\.title).joinedAsList())", systemImage: "exclamationmark.circle")
                                .foregroundStyle(.orange)
                        }
                        if !logins.isEmpty {
                            Label("Still to sign in: \(logins.map(\.title).joinedAsList())", systemImage: "person.crop.circle.badge.exclamationmark")
                                .foregroundStyle(.orange)
                        }
                    }
                }
                PluginFieldsSection(fields: plugin.manifest.fields(.settings),
                                    values: model.plugins.settingValues(for: plugin.id).merging(draft) { $1 },
                                    accounts: plugin.manifest.accounts ?? [],
                                    signedIn: { field in
                                        plugin.manifest.account(field.account).flatMap { model.isSignedIn(plugin, $0) }
                                    },
                                    onAccount: { field in login = model.loginRequest(plugin, account: field.account) },
                                    onSignOut: { field in
                                        guard let account = plugin.manifest.account(field.account) else { return }
                                        Task { await model.signOut(plugin, account) }
                                    }) { field, value in
                    let saved = model.plugins.settingValues(for: plugin.id)[field.name] ?? field.value
                    draft[field.name] = value == saved ? nil : value
                }
                // Declared accounts that no `account` field shows: the user can still sign in and
                // clear the login here (plan section 1.7: "Clear Login" is on the plugin's page).
                let fieldAccounts = Set(plugin.manifest.fields(.settings).filter { $0.kind == .account }
                    .compactMap { plugin.manifest.account($0.account)?.id })
                let otherAccounts = (plugin.manifest.accounts ?? []).filter { !fieldAccounts.contains($0.id) }
                if !otherAccounts.isEmpty {
                    Section("Sign In") {
                        ForEach(otherAccounts, id: \.id) { account in
                            AccountRow(account: account, signedIn: model.isSignedIn(plugin, account),
                                       onLogin: { login = model.loginRequest(plugin, account: account.id) },
                                       onSignOut: { Task { await model.signOut(plugin, account) } })
                        }
                    }
                }
                if let info = plugin.manifest.userscript {
                    UserscriptInfoSection(info: info)
                    #if !STORE_BUILD
                    if plugin.namespace == UserscriptInstaller.namespace {
                        UserscriptUpdateSection(plugin: plugin, reviewing: $reviewing)
                    }
                    #endif
                }
                if let unsupported = plugin.manifest.unsupported, !unsupported.isEmpty {
                    Section("Unsupported Functions") {
                        ForEach(unsupported, id: \.self) { Text($0) }
                    }
                }
                if plugin.manifest.showsWebsites {
                    BrowserPreferencesSection(plugin: plugin)
                }
                if plugin.manifest.screen?.browser?.attach != nil {
                    AttachedScriptsSection(plugin: plugin)
                }
                if plugin.manifest.type == .script {
                    ScriptHostsSection(plugin: plugin)
                }
                if plugin.cookieCustodyAdjustable {
                    CookieCustodySection(plugin: plugin)
                }
                #if !STORE_BUILD
                if let source = model.markets.source(of: plugin) {
                    LabeledContent("Source", value: source.isEnabled ? source.name : L("\(source.name) (disabled)"))
                }
                #endif
                if let release = model.markets.installedRelease(plugin.id) {
                    Section {
                        ReleaseRows(release: release)
                    } header: {
                        Text("Origin")
                    } footer: {
                        Text(release.explanation)
                    }
                }
                // The user's custody choice changes the manifest the app uses: show the current one.
                PermissionsSection(manifest: model.plugins.plugin(plugin.id)?.manifest ?? plugin.manifest)
                if !folders.isEmpty { foldersSection }
                if let current = model.plugins.plugin(plugin.id) {
                    Section {
                        NavigationLink {
                            FirewallView(owner: .plugin(declared: current.declaredFirewall, name: current.manifest.name,
                                                        pages: current.manifest.screen?.permissions.web != nil),
                                         rules: Binding(get: { model.plugins.plugin(plugin.id)?.userFirewall ?? FirewallRules() },
                                                        set: { model.plugins.saveFirewall($0, for: plugin.id) }))
                        } label: {
                            LabeledContent("Firewall||settings", value: current.userFirewall.isEmpty ? "" : current.userFirewall.summary)
                        }
                    }
                }
                Section {
                    NavigationLink("Log") { LogView(lines: model.plugins.logLines(plugin.id)) { model.plugins.clearLog(plugin.id) } }
                    LabeledContent("Version", value: plugin.manifest.version)
                    if let author = plugin.builtin ? L("Built-in") : plugin.manifest.author { LabeledContent("Author", value: author) }
                    if let homepage = plugin.manifest.homepage, let url = URL(string: homepage) {
                        Link("Home Page", destination: url)
                    }
                    if let reports = OfficialSource.reports(on: plugin) { Link("Report a Problem", destination: reports) }
                }
                if !plugin.builtin {
                    Section { Button("Remove Plug-in", role: .destructive) { removing = plugin } }
                }
            }
            .removePluginAlert($removing) { close() }
            .asks($deletion)
            .onAppear(perform: loadFolders)
            .navigationTitle(plugin.manifest.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if draft.isEmpty {
                    if column == nil { ToolbarItem(placement: .confirmationAction) { Button("Done") { close() } } }
                } else {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { close() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            do {
                                try model.plugins.saveSettings(draft, for: plugin.id)
                                close()
                            } catch { failure = error.localizedDescription }
                        }
                    }
                }
            }
            .interactiveDismissDisabled(!draft.isEmpty)
            .signsIn($login)
            #if !STORE_BUILD
            .sheet(item: $reviewing) { UserscriptInstallView(request: $0).environment(model) }
            #endif
            .task { await model.refreshAccounts(plugin) }
        }
    }

    /// The user's folders it was given (`prompt.folder`).
    private var foldersSection: some View {
        Section("Folders") {
            ForEach(folders) { folder in
                let name = model.pluginService.desk.folders?.name(folder) ?? ""
                LabeledContent { FolderAccess(writable: folder.writable) } label: { Label(name, systemImage: "folder") }
                    .deletes("Take Back Access", "folder.badge.minus") {
                        deletion = Deletion(title: L("Take back access to \"\(name)\"?"), button: L("Take Back Access")) {
                            model.pluginService.desk.folders?.takeBack(folder.id)
                            loadFolders()
                        }
                    }
            }
        }
    }

    private func loadFolders() { folders = model.pluginService.desk.folders?.all(of: plugin.id) ?? [] }
}

/// One declared account: whether it is signed in, sign in, and clear the login.
private struct AccountRow: View {
    let account: PluginAccount
    let signedIn: Bool?
    let onLogin: () -> Void
    let onSignOut: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(account.title ?? account.id)
                if let host = account.siteHost { Text(host).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if signedIn == true {
                Text("Signed in").foregroundStyle(.secondary)
                Menu {
                    Button("Sign In Again", action: onLogin)
                    Button("Sign Out (Clear This Site's Login)", role: .destructive, action: onSignOut)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Account Options")
            } else {
                Button("Sign In", action: onLogin).buttonStyle(.borderless)
            }
        }
    }
}

/// Declared fields (plan section 6), the same format in settings, the new-task window and the
/// task detail page. The app does not interpret the values.
struct PluginFieldsSection: View {
    let fields: [PluginField]
    let values: [String: JSONValue]
    var accounts: [PluginAccount] = []
    /// Whether an account field is signed in; nil when the app cannot tell.
    var signedIn: (PluginField) -> Bool? = { _ in nil }
    var onAccount: ((PluginField) -> Void)?
    var onSignOut: ((PluginField) -> Void)?
    /// Those that can't be used now, by their names.
    var disabled: Set<String> = []
    /// The values may change by themselves: what is not typed shows them as they are.
    var isLive = false
    let onChange: (PluginField, JSONValue) -> Void
    @State private var edited: [String: JSONValue] = [:]
    @State private var showsDetails = false

    var body: some View {
        let folded = fields.filter(isFolded)
        ForEach(fields.filter { !isFolded($0) }) { section($0) }
        if !folded.isEmpty {
            Section {
                Button(showsDetails ? "Hide Details" : "Show Details (\(folded.count))") {
                    withAnimation { showsDetails.toggle() }
                }
            }
            if showsDetails { ForEach(folded) { section($0) } }
        }
    }

    /// An `advanced` field, unless it is required and still empty.
    private func isFolded(_ field: PluginField) -> Bool {
        guard field.advanced == true else { return false }
        guard field.required == true else { return true }
        let value = value(field)
        return value != nil && value != .null && value?.displayString.isEmpty == false
    }

    private func section(_ field: PluginField) -> some View {
        Section {
            row(field).disabled(disabled.contains(field.name))
        } header: {
            // Rows that show their own title (switches, menus, buttons, accounts) need no header.
            if [.string, .number, .secret].contains(field.kind) {
                if field.required == true { Text(L("\(field.title) (required)")) } else { title(field) }
            }
        } footer: {
            if let d = field.description { Text(d) }
        }
    }

    /// The title is above the field already.
    private var noPrompt: Text { Text(verbatim: "") }

    private func value(_ field: PluginField) -> JSONValue? {
        (isLive && ![.string, .number, .secret].contains(field.kind) ? nil : edited[field.name]) ?? values[field.name] ?? field.value
    }

    /// Its name, with a symbol where it has one.
    @ViewBuilder
    private func title(_ field: PluginField) -> some View {
        if let icon = field.icon { Label(field.title, systemImage: icon) } else { Text(field.title) }
    }

    private func set(_ field: PluginField, _ value: JSONValue) {
        edited[field.name] = value
        onChange(field, value)
    }

    @ViewBuilder
    private func row(_ field: PluginField) -> some View {
        switch field.kind {
        case .select:
            Picker(selection: Binding(get: { value(field) ?? .null }, set: { set(field, $0) })) {
                ForEach(field.options ?? [], id: \.value) { Text($0.label).tag($0.value) }
            } label: { title(field) }
        case .boolean:
            Toggle(isOn: Binding(
                get: { if case .bool(let b) = value(field) { return b } else { return false } },
                set: { set(field, .bool($0)) })) { title(field) }
        case .secret:
            SecureField(field.title, text: Binding(
                get: { value(field)?.displayString ?? "" },
                set: { set(field, .string($0)) }), prompt: noPrompt)
            .labelsHidden()
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        case .account:
            let account = accounts.first { $0.id == field.account } ?? accounts.first
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(account?.title ?? field.title)
                    if let host = account?.siteHost { Text(host).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if signedIn(field) == true {
                    Text("Signed in").foregroundStyle(.secondary)
                    Menu {
                        Button("Sign In Again") { onAccount?(field) }
                        if onSignOut != nil {
                            Button("Sign Out (Clear This Site's Login)", role: .destructive) { onSignOut?(field) }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Account Options")
                } else {
                    Button("Sign In") { onAccount?(field) }
                        .buttonStyle(.borderless)
                        .disabled(onAccount == nil || account == nil)
                }
            }
        case .action:
            Button { onChange(field, .bool(true)) } label: { title(field) }
        case .link:
            LabeledContent(field.title, value: value(field)?.displayString ?? "")
        case .number:
            TextField(field.title, text: Binding(
                get: { value(field)?.displayString ?? "" },
                set: { set(field, Double($0).map(JSONValue.number) ?? .string($0)) }), prompt: noPrompt)
            .labelsHidden()
            .keyboardType(.decimalPad)
        case .string:
            TextField(field.title, text: Binding(
                get: { value(field)?.displayString ?? "" },
                set: { set(field, .string($0)) }), prompt: noPrompt, axis: .vertical)
            .labelsHidden()
            .lineLimit(1...6)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        }
    }
}

/// What the plugin may do, from its reviewed permissions.
private struct PermissionsSection: View {
    let manifest: PluginManifest

    var body: some View {
        let areas: [(String, PluginArea)] = [(L("Operation Logic"), manifest.operation), (L("Engine"), manifest.engine),
                                             (L("Runtime"), manifest.runtime)].compactMap { name, area in
            area.map { (name, $0) }
        }
        if !areas.isEmpty {
            Section("Permissions") {
                ForEach(areas, id: \.0) { name, area in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(manifest.type == .script ? L("Scripts") : name).font(.subheadline.weight(.medium))
                        Text(manifest.type == .script ? area.permissions.scriptSummary : area.permissions.summary(in: manifest.allPermissions))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

/// A plugin that lets the user choose how its login is kept (plan section 9, `cookiesAdjustable`):
/// custody keeps the HttpOnly cookies in the local proxy, out of reach of pages and scripts.
private struct CookieCustodySection: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin

    var body: some View {
        let current = model.plugins.plugin(plugin.id) ?? plugin
        let byDefault = (current.declaredCookies ?? current.manifest.permissions.cookies) != .read
        Section {
            Toggle("Manage Logins", isOn: Binding(get: { current.cookieCustody }, set: { on in
                model.setCookieCustody(on == byDefault ? nil : on, for: current)
            }))
        } header: {
            Text("Logins")
        } footer: {
            Text("While on, pages, plug-in code and scripts can't read your logins.")
        }
    }
}

/// A browser plugin's own switches (plan sections 1.7 and 10): clear the sites' data (sign-ins) its
/// browser keeps. (Downloads always open the new-task window, plan section 7.)
private struct BrowserPreferencesSection: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin
    @State private var askingToClear = false

    var body: some View {
        Section {
            Button("Clear Website Data and Logins", role: .destructive) { askingToClear = true }
                .confirmationDialog("Clear the cookies, logins and cache of \"\(plugin.manifest.name)\"?", isPresented: $askingToClear,
                                    titleVisibility: .visible) {
                    Button("Clear", role: .destructive) {
                        Task { await model.browser(for: plugin)?.clearWebsiteData() }
                    }
                }
        } header: {
            Text(plugin.manifest.website == nil ? "Browser" : "Website")
        }
    }
}

extension AreaPermissions {
    /// One line per kind of permission, for the settings page and the market's install link.
    var summary: String { summary(in: self) }

    /// - Parameter all: what the plugin may do in all its areas.
    func summary(in all: AreaPermissions) -> String {
        let p = self
        var lines: [String] = []
        if !p.network.isEmpty {
            lines.append(p.network.contains(HostPattern("*")) ? L("Connect to: any site") : L("Connect to: \(p.network.map(\.raw).joinedAsList())"))
        }
        switch p.cookies {
        case .read: lines.append(p.cookiesAdjustable ? L("Read logins (can be changed to managed in settings)") : L("Read logins"))
        case .managed where all.readsCookies: lines.append(L("Read logins (it makes its own connections)"))
        case .managed: lines.append(p.cookiesAdjustable ? L("Use logins (attached by the app; can be changed to not managed in settings)") : L("Use logins (attached by the app)"))
        case .none: if p.cookiesAdjustable { lines.append(L("Doesn't touch logins (can be changed to not managed in settings)")) }
        }
        if let web = p.web {
            var w: [String] = []
            if web.script != nil { w.append(L("Run code in pages")) }
            if !web.navigate.isEmpty {
                w.append(web.navigate.contains(HostPattern("*")) ? L("open any site") : L("open \(web.navigate.map(\.raw).joinedAsList())"))
            }
            if web.sniff?.isEmpty == false { w.append(L("Detect media")) }
            if web.handling(.page) != .off || web.handling(.user) != .off { w.append(L("download files from pages")) }
            if web.leaving != .off { w.append(L("open other apps")) }
            if web.hiddenOnly == true { w.append(L("open only hidden pages")) }
            if !w.isEmpty { lines.append(L("Web pages: \(w.joinedAsList())")) }
        }
        if !p.sockets.isEmpty { lines.append(L("Sockets: \(p.sockets.joinedAsList())")) }
        if p.tasks { lines.append(L("Add download tasks")) }
        // The built-in ones are anybody's.
        let others = p.engines.filter { !EngineRef.isOwn($0) }
        if !others.isEmpty { lines.append(L("Hand tasks over to other plug-ins' engines: \(others.joinedAsList())")) }
        if p.storage { lines.append(L("Store data")) }
        return lines.isEmpty ? L("None") : lines.joined(separator: "\n")
    }

    /// A script plugin's (plan section 14): where its code runs, and what it may do from there. Pages,
    /// downloads and sign-ins are the host browser's, so they are not listed.
    var scriptSummary: String {
        var lines = [web?.script == "page" ? L("Runs in the page's own context (can see the page's variables)") : L("Runs in its own context (apart from the page and other scripts)")]
        if !network.isEmpty {
            lines.append(network.contains(HostPattern("*")) ? L("Connect to: any site") : L("Connect to: \(network.map(\.raw).joinedAsList())"))
        }
        if tasks { lines.append(L("Add download tasks")) }
        if storage { lines.append(L("Store data")) }
        return lines.joined(separator: "\n")
    }
}

/// A host browser's script plugins (plan section 14): what it lets in, and the same ticks as its
/// "Userscripts" menu, for every page.
private struct AttachedScriptsSection: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin

    var body: some View {
        if let browser = model.browser(for: plugin) { scripts(browser) }
    }

    @ViewBuilder
    private func scripts(_ browser: RichBrowser) -> some View {
        let _ = browser.scriptsVersion
        let scripts = browser.attachableScripts
        if !scripts.isEmpty {
            Section {
                ForEach(scripts) { script in
                    Toggle(isOn: Binding(get: { browser.isOn(script) }, set: { browser.setScript(script, on: $0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(script.plugin.manifest.name)
                            Text(script.revoked ? (model.markets.revocationMessage(script.plugin) ?? L("Delisted"))
                                                : (script.mode == .auto ? L("Loads automatically") : L("Loads when checked")))
                                .font(.caption).foregroundStyle(script.revoked ? .red : .secondary)
                        }
                    }
                }
            } header: {
                Text("Scripts")
            } footer: {
                Text("Checked scripts can see the pages in this browser, including what's shown after signing in.")
            }
        }
    }
}

/// A script plugin's page (plan section 14): which pages it is for, and which browsers let it run.
private struct ScriptHostsSection: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin

    var body: some View {
        let scripts = plugin.manifest.attachedScripts
        // A userscript's rules as written (the converted ones may be regular expressions).
        let written = plugin.manifest.userscript.flatMap(UserscriptConversion.writtenRules)
        let rules = written?.includes ?? scripts.flatMap { $0.matches + ($0.includes ?? []) }
        let excluded = written?.excludes ?? scripts.flatMap { ($0.excludes ?? []) + ($0.excludeMatches ?? []) }
        let hosts = model.plugins.enabledPlugins.compactMap { host -> (InstalledPlugin, AttachMode)? in
            guard let mode = host.manifest.screen?.browser?.attach?.mode(for: plugin.id) else { return nil }
            return (host, mode)
        }
        Section {
            ForEach(rules, id: \.self) { Text($0).font(.caption.monospaced()) }
            ForEach(excluded, id: \.self) { rule in
                LabeledContent { Text(rule).font(.caption.monospaced()) } label: { Text("Except").font(.caption) }
            }
        } header: {
            Text("Pages It Runs On")
        }
        Section {
            if hosts.isEmpty {
                Text("No browser accepts it at the moment").foregroundStyle(.secondary)
            }
            ForEach(hosts, id: \.0.id) { host, mode in
                LabeledContent(host.manifest.name, value: mode == .auto ? L("Loads automatically") : L("Loads when checked"))
            }
        } header: {
            Text("Browsers It Can Run In")
        }
    }
}


/// What a userscript says about itself (plan section 14, matching the official Tampermonkey): `@antifeature`
/// first, as Tampermonkey shows it before installing; then `@tag`, `@supportURL`, `@copyright`.
#if !STORE_BUILD
/// A side-loaded script's updates (plan section 14): from its `@updateURL` / `@downloadURL`, or where
/// it came from. More permissions than before: the user decides again.
private struct UserscriptUpdateSection: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin
    @Binding var reviewing: UserscriptInstallRequest?

    var body: some View {
        let installer = model.userscriptInstaller
        let urls = UserscriptInstaller.updateURLs(of: plugin)
        Section {
            if installer.checking.contains(plugin.id) {
                HStack { ProgressView(); Text("Checking...").foregroundStyle(.secondary) }
            } else {
                Button("Check for Updates") { installer.checkUpdate(plugin) }
                    .disabled(urls == nil)
            }
            if let result = installer.results[plugin.id] { Text(result).font(.callout).foregroundStyle(.secondary) }
            if let update = installer.pending[plugin.id] {
                Button("See What Version \(update.manifest.version) Asks For") { reviewing = update }
            }
        } header: {
            Text("Update")
        } footer: {
            if let urls {
                Text("Checked at \(urls.check.host ?? urls.check.absoluteString).")
            } else {
                Text("This script has no update address.")
            }
        }
    }
}
#endif

/// Also on the side-loading sheet (`UserscriptInstallView`), before installing.
struct UserscriptInfoSection: View {
    let info: UserscriptCompat

    var body: some View {
        let antifeatures = info.antifeatures ?? []
        if !antifeatures.isEmpty || info.tags != nil || info.supportURL != nil || info.copyright != nil || info.unwrap == true {
            Section {
                ForEach(antifeatures, id: \.self) { item in
                    Label(Self.describe(item), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if let tags = info.tags { LabeledContent("Tags", value: tags.joinedAsList()) }
                if let support = info.supportURL.flatMap(URL.init(string:)), ["http", "https"].contains(support.scheme?.lowercased() ?? "") {
                    Link("Report a Problem", destination: support)
                }
                if let copyright = info.copyright { LabeledContent("Copyright", value: copyright) }
                if info.unwrap == true { Text("Runs directly in the page (`@unwrap`) and can't use GM_* functions.").font(.footnote) }
            } header: {
                Text("About the Script")
            } footer: {
                if !antifeatures.isEmpty { Text("Stated by the script's author.") }
            }
        }
    }

    /// `ads ...`, `tracking ...`, `miner ...` (and anything else as written).
    static func describe(_ antifeature: String) -> String {
        let parts = antifeature.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        let kind = parts.first.map { String($0).lowercased() } ?? ""
        let what: String
        switch kind {
        case "ads": what = L("Shows ads")
        case "tracking": what = L("Tracks usage")
        case "miner": what = L("Mines cryptocurrency on your device")
        case "referral-link": what = L("Adds referral links")
        case "membership": what = L("Some features need a paid membership")
        case "payment": what = L("Costs money")
        default: return antifeature
        }
        return parts.count > 1 ? L("\(what): \(String(parts[1]))") : what
    }
}
