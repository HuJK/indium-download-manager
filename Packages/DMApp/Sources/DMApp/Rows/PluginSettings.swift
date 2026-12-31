import DMCore
import DMMarket
import DMRuntime
import DMWeb
import Foundation
import Observation

/// A plug-in's page in the settings (App/UI/PluginSettingsView.swift): its fields, the switch, what it may do, and its log.
@MainActor
@Observable
final class PluginSettings {
    @ObservationIgnored private let opened: InstalledPlugin
    /// As it is now: it may be updated while this is open.
    private var plugin: InstalledPlugin { model.plugins.plugin(opened.id) ?? opened }
    @ObservationIgnored private let program: any RowsProgram
    /// It is beside the list of the settings, and stays; else it is a window over another.
    @ObservationIgnored private let isInList: Bool
    @ObservationIgnored var page: FormPage?
    /// What the user changed and has not saved: "Save" keeps it, and tells the plug-in.
    private var draft: [String: JSONValue] {
        get { isInList ? program.pageState.settingsDrafts[plugin.id] ?? [:] : ownDraft }
        set { if isInList { program.pageState.settingsDrafts[plugin.id] = newValue.isEmpty ? nil : newValue } else { ownDraft = newValue } }
    }
    private var ownDraft: [String: JSONValue] = [:]
    /// Why that could not be saved.
    private var failure: String?
    private var folders: [PickedFolders.Folder] = []
    private var showsDetails = false
    private var model: AppModel { program.model }

    init(_ plugin: InstalledPlugin, _ program: any RowsProgram, isInList: Bool = false) {
        (opened, self.program, self.isInList) = (plugin, program, isInList)
        loadFolders()
        Task { await model.refreshAccounts(plugin) }
    }

    private func close() {
        (draft, failure) = ([:], nil)
        if let page, !isInList { program.places.close(page.id) }
    }
    private func loadFolders() { folders = model.pluginService.desk.folders?.all(of: plugin.id) ?? [] }
    private func push(_ page: FormPage) { if let own = self.page { program.places.push(page, over: own.id) } }
    private func signIn(_ account: String?) { if let request = model.loginRequest(plugin, account: account) { program.signIn(request) } }

    private func save() {
        do {
            try model.plugins.saveSettings(draft, for: plugin.id)
            close()
        } catch { failure = error.localizedDescription }
    }

    var form: Form {
        // Removed: this is asked for once more before the page goes. What it reads would be made anew for the plug-in, and stay.
        guard let current = model.plugins.plugin(opened.id) else { return Form(opened.manifest.name) }
        let manifest = current.manifest
        var form = Form(manifest.name) {
            failure.map { text in Group { Row.note(text, color: "red") } }
            model.markets.revocationMessage(plugin).map { warning in
                Group(note: L("This version can't be installed any more; one already installed still works.")) { Row.note(warning, color: "red").with { $0.symbol = "exclamationmark.triangle.fill" } }
            }
            if model.plugins.isIncompatible(plugin.id) { Group { Row.note(L("Not supported by this version"), color: "red").with { $0.symbol = "exclamationmark.triangle.fill" } } }
            if !plugin.builtin { Group { Row.toggle(L("Enabled"), model.plugins.isEnabled(plugin.id)) { self.model.setEnabled(self.plugin, $0) } } }
            missing
            fields
            otherAccounts
            if let info = manifest.userscript {
                userscriptInfo(info, model.platform.open)
                if plugin.namespace == UserscriptInstaller.namespace { updates }
            }
            if let unsupported = manifest.unsupported, !unsupported.isEmpty { Group(L("Unsupported Functions")) { unsupported.map { Row.note($0) } } }
            if manifest.showsWebsites { websites }
            if manifest.screen?.browser?.attach != nil { scripts }
            if manifest.type == .script { hosts }
            if plugin.cookieCustodyAdjustable { custody }
            Group { model.markets.source(of: plugin).map { Row.fact(L("Source"), $0.isEnabled ? $0.name : L("\($0.name) (disabled)")) } }
            model.markets.installedRelease(plugin.id).map { release in Group(L("Origin"), note: release.explanation) { release.rows } }
            // The user's custody choice changes the manifest the app uses: the current one is shown.
            permissions(manifest)
            folderGroup
            firewall(current)
            Group {
                Row.link(L("Log")) { [plugin, program] in self.push(FormPage { Form(L("Log")).with { $0.log = program.log(of: plugin.id) } }) }
                Row.fact(L("Version"), manifest.version)
                (plugin.builtin ? L("Built-in") : manifest.author).map { Row.fact(L("Author"), $0) }
                manifest.homepage.flatMap(URL.init(string:)).map { url in Row.button(L("Home Page")) { self.model.platform.open(url) } }
                OfficialSource.reports(on: plugin).map { url in Row.button(L("Report a Problem")) { self.model.platform.open(url) } }
            }
            if !plugin.builtin {
                Group { Row.button(L("Remove Plug-in"), isDangerous: true, confirm: program.removal(of: plugin)) {
                    self.close()
                    self.model.uninstall(self.plugin)
                } }
            }
        }
        if draft.isEmpty { form.bar = isInList ? [] : [Action(L("Done"), isBold: true) { self.close() }] } else {
            form.leading = Action(L("Cancel")) { self.close() }
            form.bar = [Action(L("Save"), isBold: true) { self.save() }]
        }
        return form
    }

    private var missing: Group {
        let settings = model.plugins.missingSettings(for: plugin.id), logins = model.accountsNeedingLogin(plugin)
        return Group {
            if !settings.isEmpty { Row.note(L("Still to fill in: \(settings.map(\.title).joinedAsList())"), color: "orange").with { $0.symbol = "exclamationmark.circle" } }
            if !logins.isEmpty { Row.note(L("Still to sign in: \(logins.map(\.title).joinedAsList())"), color: "orange").with { $0.symbol = "person.crop.circle.badge.exclamationmark" } }
        }
    }

    private var fields: [Group] {
        let accounts = plugin.manifest.accounts ?? []
        return FieldGroups(fields: plugin.manifest.fields(.settings), values: model.plugins.settingValues(for: plugin.id).merging(draft) { $1 }, accounts: accounts,
                           signedIn: { field in self.plugin.manifest.account(field.account).flatMap { self.model.isSignedIn(self.plugin, $0) } },
                           onAccount: { self.signIn($0.account) },
                           onSignOut: { field in if let account = self.plugin.manifest.account(field.account) { Task { await self.model.signOut(self.plugin, account) } } },
                           showsDetails: showsDetails, onDetails: { self.showsDetails.toggle() }) { field, value in
            let saved = self.model.plugins.settingValues(for: self.plugin.id)[field.name] ?? field.value
            self.draft[field.name] = value == saved ? nil : value
        }.groups
    }

    /// Accounts that no field shows: the user can still sign in and clear the login here.
    private var otherAccounts: Group {
        let shown = Set(plugin.manifest.fields(.settings).filter { $0.kind == .account }.compactMap { plugin.manifest.account($0.account)?.id })
        return Group(L("Sign In")) {
            (plugin.manifest.accounts ?? []).filter { !shown.contains($0.id) }.map { account in
                accountRow(account, title: account.id, signedIn: model.isSignedIn(plugin, account), { self.signIn(account.id) }) { Task { await self.model.signOut(self.plugin, account) } }
            }
        }
    }

    /// A side-loaded script's updates.
    private var updates: Group {
        let installer = model.userscriptInstaller, urls = UserscriptInstaller.updateURLs(of: plugin)
        return Group(L("Update"), note: urls.map { L("Checked at \($0.check.host ?? $0.check.absoluteString).") } ?? L("This script has no update address.")) {
            if installer.checking.contains(plugin.id) { Row.note(L("Checking...")) } else { Row.button(L("Check for Updates"), isEnabled: urls != nil) { installer.checkUpdate(self.plugin) } }
            installer.results[plugin.id].map { Row.note($0) }
            installer.pending[plugin.id].map { update in Row.button(L("See What Version \(update.manifest.version) Asks For")) { self.program.askToInstall(update) } }
        }
    }

    private var websites: Group {
        Group(plugin.manifest.website == nil ? L("Browser") : L("Website")) {
            Row.button(L("Clear Website Data and Logins"), isDangerous: true, confirm: .init(title: L("Clear the cookies, logins and cache of \"\(plugin.manifest.name)\"?"), message: nil, button: L("Clear"))) {
                Task { await self.model.browser(for: self.plugin)?.clearWebsiteData() }
            }
        }
    }

    private func loads(_ mode: AttachMode) -> String { mode == .auto ? L("Loads automatically") : L("Loads when checked") }

    /// What the browser lets in, and the same ticks as its "Userscripts" menu.
    private var scripts: Group? {
        guard let browser = model.browser(for: plugin) else { return nil }
        _ = browser.scriptsVersion
        let all = browser.attachableScripts
        guard !all.isEmpty else { return nil }
        return Group(L("Scripts"), note: L("Checked scripts can see the pages in this browser, including what's shown after signing in.")) {
            all.map { script in
                Row.toggle(script.plugin.manifest.name, browser.isOn(script), detail: script.revoked ? model.markets.revocationMessage(script.plugin) ?? L("Delisted") : loads(script.mode)) { browser.setScript(script, on: $0) }
                    .with { $0.key = script.id }
            }
        }
    }

    /// Which pages a script is for, and which browsers let it run.
    private var hosts: [Group] {
        let scripts = plugin.manifest.attachedScripts
        // A userscript's rules as written (the converted ones may be regular expressions).
        let written = plugin.manifest.userscript.flatMap(UserscriptConversion.writtenRules)
        let rules = written?.includes ?? scripts.flatMap { $0.matches + ($0.includes ?? []) }
        let excluded = written?.excludes ?? scripts.flatMap { ($0.excludes ?? []) + ($0.excludeMatches ?? []) }
        let browsers = model.plugins.enabledPlugins.compactMap { host -> (InstalledPlugin, AttachMode)? in host.manifest.screen?.browser?.attach?.mode(for: plugin.id).map { (host, $0) } }
        return [
            Group(L("Pages It Runs On")) {
                rules.map { Row.note($0, color: "primary").with { $0.isCode = true } }
                excluded.map { Row.fact(L("Except"), $0).with { $0.isCode = true } }
            },
            Group(L("Browsers It Can Run In")) {
                if browsers.isEmpty { Row.note(L("No browser accepts it at the moment")) }
                browsers.map { Row.fact($0.0.manifest.name, loads($0.1)) }
            },
        ]
    }

    private var custody: Group {
        let current = model.plugins.plugin(plugin.id) ?? plugin, byDefault = (current.declaredCookies ?? current.manifest.permissions.cookies) != .read
        return Group(L("Logins"), note: L("While on, pages, plug-in code and scripts can't read your logins.")) {
            Row.toggle(L("Manage Logins"), current.cookieCustody) { self.model.setCookieCustody($0 == byDefault ? nil : $0, for: current) }
        }
    }

    private func permissions(_ manifest: PluginManifest) -> Group {
        let areas = [(L("Operation Logic"), manifest.operation), (L("Engine"), manifest.engine), (L("Runtime"), manifest.runtime)]
        return Group(L("Permissions")) {
            areas.compactMap { name, area in
                area.map { Row.card(manifest.type == .script ? L("Scripts") : name, detail: manifest.type == .script ? $0.permissions.scriptSummary : $0.permissions.summary(in: manifest.allPermissions)) }
            }
        }
    }

    /// The user's folders it was given (`prompt.folder`).
    private var folderGroup: Group {
        Group(L("Folders")) {
            folders.map { folder in
                let name = model.pluginService.desk.folders?.name(folder) ?? ""
                return Row.card(name, key: folder.id, symbol: "folder").with { $0.value = folder.writable ? L("Read and Write") : L("Read Only") }
                    .deletes(L("Take Back Access"), "folder.badge.minus", asks: .init(title: L("Take back access to \"\(name)\"?"), message: nil, button: L("Take Back Access"))) {
                        self.model.pluginService.desk.folders?.takeBack(folder.id)
                        self.loadFolders()
                    }
            }
        }
    }

    private func firewall(_ current: InstalledPlugin) -> Group {
        Group {
            Row.link(L("Firewall||settings"), value: current.userFirewall.isEmpty ? nil : current.userFirewall.summary) {
                let pages = FirewallPages(self.program, .plugin(declared: current.declaredFirewall, name: current.manifest.name, pages: current.manifest.screen?.permissions.web != nil),
                                          get: { self.model.plugins.plugin(self.plugin.id)?.userFirewall ?? FirewallRules() }, set: { self.model.plugins.saveFirewall($0, for: self.plugin.id) })
                self.push(pages.page)
            }
        }
    }
}
