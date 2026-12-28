import DMCore
import DMMarket
import DMRuntime
import Foundation
import Observation

extension InstalledPlugin {
    /// Whether there is anything on its page in the settings.
    var hasSettingsPage: Bool { !builtin || manifest.settings?.isEmpty == false || manifest.screen?.browser != nil }
    var picture: String? { manifest.icon.map { directory.appendingPathComponent($0).path } }
    var symbol: String { manifest.showsWebsites ? "safari" : "puzzlepiece.extension" }

    var parts: [String] {
        var labels: [String] = []
        if manifest.type == .daemon { labels.append(L("Daemon")) }
        if manifest.type == .script { labels.append(L("Attached Script")) }
        if manifest.website != nil { labels.append(L("Website")) } else if manifest.mainPage != nil { labels.append(L("Interface")) }
        if manifest.screen?.browser != nil { labels.append(L("Browser")) }
        if manifest.engine != nil { labels.append(L("Engine")) }
        if manifest.isGopeedCompat { labels.append("Gopeed") }
        if manifest.isUserscriptCompat { labels.append(L("Userscripts")) }
        return labels
    }
}

/// The pages about plug-ins (App/UI/PluginsView.swift, PluginManagerView.swift, MarketInstallView.swift, UserscriptInstallView.swift).
@MainActor
extension RowsProgram {
    // MARK: The tab

    func pluginsTab() -> FormPage {
        FormPage { [unowned self] in
            let updates = model.markets.updates.count
            var manage = Action(updates > 0 ? "\(L("Manage")) \(updates)" : L("Manage")) { self.managePlugins() }
            manage.isBold = updates > 0
            return Form(L("Plug-ins"), bar: [manage]) {
                Group { model.plugins.plugins.map(row) }
            }.with { $0.isList = true }
        }
    }

    private func row(_ plugin: InstalledPlugin) -> Row {
        let isOn = model.plugins.isActive(plugin.id), needs = model.plugins.missingSettings(for: plugin.id) + model.accountsNeedingLogin(plugin)
        var chips: [Row.Chip] = []
        if plugin.namespace == OfficialSource.unsigned.id { chips.append(.init(text: L("Unsigned"), color: "orange")) }
        chips += plugin.parts.map { .init(text: $0, color: "blue") }
        if let revoked = model.markets.revocationNote(plugin) { chips.append(.init(text: revoked, color: "red")) }
        if model.plugins.isIncompatible(plugin.id) { chips.append(.init(text: L("Not supported by this version"), color: "red")) } else if !isOn { chips.append(.init(text: L("Disabled"), color: "gray")) }
        if isOn, !needs.isEmpty { chips.append(.init(text: needs.contains { $0.kind == .account } ? L("Sign-in Needed") : L("Setup Needed"), color: "orange")) }
        var buttons: [Action] = []
        if plugin.hasSettingsPage { buttons.append(Action(L("Settings"), "slider.horizontal.3") { self.openSettings(of: plugin) }) }
        if plugin.manifest.mainPage != nil || plugin.manifest.screen?.browser != nil { buttons.append(Action(L("Run"), isEnabled: isOn, isBold: true) { self.model.run(plugin) }) }
        return Row.card(plugin.manifest.name, key: plugin.id, symbol: plugin.symbol, color: "blue", detail: plugin.manifest.summary, chips: chips, buttons: buttons).with {
            ($0.aside, $0.picture, $0.isPale) = (plugin.manifest.version, plugin.picture, !isOn)
            // The market's reason.
            if let reason = model.plugins.revocationReason(plugin.id) { $0.more = [reason] }
        }
    }

    // MARK: Manage Plug-ins

    func managePlugins() {
        let state = PluginManager(self)
        places.push(FormPage(gone: { state.end() }) { state.form }, on: .plugins)
    }

    /// Over the window the user is in.
    /// - Parameter gone: told when it closes.
    func openSettings(of plugin: InstalledPlugin, gone: (() -> Void)? = nil) {
        let state = PluginSettings(plugin, self)
        places.open(FormPage(gone: { [model] in
            Task { await model.refreshAllAccounts() }
            gone?()
        }) { state.form }, .here).then { state.page = $0 }
    }

    /// Before a plug-in and its data go.
    func removal(of plugin: InstalledPlugin) -> Action.Confirm {
        .init(title: L("Remove \"\(plugin.manifest.name)\"?"), message: L("Its settings, logins and stored data are deleted with it. Downloaded files stay."), button: L("Remove"))
    }

    // MARK: Before something is installed

    func askToInstall(_ prepared: MarketService.Prepared) {
        let manifest = prepared.manifest, isUpdate = prepared.additions != nil
        var page: FormPage!
        func leave() { places.close(page.id) }
        func install() {
            do {
                try model.markets.finish(prepared)
                model.showBanner(isUpdate ? L("Updated: \(manifest.name)") : L("Installed: \(manifest.name)"))
            } catch { model.showBanner(L("Installation failed: \(error.marketText)")) }
            leave()
        }
        page = FormPage(gone: { [model] in model.markets.discard(prepared) }) {
            Form(isUpdate ? L("Update Plug-in") : L("Install Plug-in"), leading: Action(L("Cancel")) { leave() }, bar: [Action(isUpdate ? L("Update") : L("Install"), isBold: true) { install() }]) {
                Group {
                    Row.fact(L("Name"), manifest.name)
                    Row.fact(L("Version"), manifest.version)
                    Row.fact(L("Author"), prepared.entry.author)
                    Row.fact(L("Source"), prepared.source.name)
                }
                Group(L("Origin"), note: prepared.isWeaker ? L("The version you have comes from public source code; nobody has checked this one.") : prepared.release.explanation, isBad: prepared.isWeaker) {
                    prepared.release.rows
                    if let url = URL(string: prepared.entry.source.repo) { Row.button(prepared.release.closedSource ? L("From the Author") : L("Source Code")) { self.model.platform.open(url) } }
                }
                if let additions = prepared.additions, !additions.isEmpty { Group(L("More Permissions in This Version")) { additions.map { Row.note(AreaPermissions.readable($0)) } } }
                Group(isUpdate ? L("All Permissions After the Update") : L("What It Can Do")) { Row.note(manifest.type == .script ? manifest.allPermissions.scriptSummary : manifest.allPermissions.summary) }
            }
        }
        places.open(page, .here)
    }

    func askToInstall(_ request: UserscriptInstallRequest) { places.open(pageToInstall(request), .here) }

    /// A side-loaded userscript: the facts a reviewer would see, since no one reviewed it.
    func pageToInstall(_ request: UserscriptInstallRequest) -> FormPage {
        let manifest = request.manifest, meta = request.prepared.meta
        // As the script wrote them, not as the app converted them.
        let rules = meta.values("match") + meta.values("include"), excluded = meta.values("exclude-match") + meta.values("exclude")
        let grants = (manifest.userscript?.grants ?? []).filter { $0 != "none" }, hosts = manifest.permissions.network.map(\.raw)
        let version = request.replacing.map { "\($0.manifest.version) \u{2192} \(manifest.version)" } ?? manifest.version, isNew = request.replacing == nil
        func pin(_ file: UserscriptPacker.File) -> String {
            if file.kind == "@icon" { return L("Only for display") }
            return switch file.pin {
            case .integrity: L("Hash matches (SRI in the address)")
            case .registry: L("Hash matches")
            case .none: L("No fixed hash")
            }
        }
        func code(_ text: String) -> Row { Row.note(text).with { $0.isCode = true } }
        var page: FormPage!
        page = FormPage(gone: { [unowned self] in
            model.userscriptInstaller.released(request)
            for overlay in overlays where overlay.userscriptInstall?.id == request.id { overlay.userscriptInstall = nil }
        }) {
            Form(isNew ? L("Install Script") : L("Update Script"), leading: Action(L("Cancel")) { self.places.close(page.id) }, bar: [Action(isNew ? L("Install") : L("Update"), isBold: true) {
                self.model.userscriptInstaller.confirm(request)
                self.places.close(page.id)
            }]) {
                Group(note: L("Nobody has reviewed this script; install it only if you trust its author.")) {
                    Row.fact(L("Name"), manifest.name)
                    Row.fact(L("Version"), version)
                    manifest.author.map { Row.fact(L("Author"), $0) }
                    request.origin.map { Row.fact(L("Origin"), $0.host ?? $0.absoluteString) }
                    manifest.summary.map { Row.note($0, color: "primary") }
                }
                manifest.userscript.flatMap { userscriptInfo($0, self.model.platform.open) }
                if !request.changes.isEmpty { Group(L("New in This Update")) { request.changes.map { Row.note($0, color: "orange").with { $0.symbol = "exclamationmark.triangle" } } } }
                Group(L("Sites It Runs On")) {
                    if rules.isEmpty { Row.note(L("None (doesn't run by itself)")) }
                    rules.map { code($0).with { $0.color = "primary" } }
                    excluded.map { code(L("Except \($0)")) }
                }
                Group(L("Functions (@grant)")) {
                    if grants.isEmpty { Row.note(L("Only changes how pages look and what they show")) }
                    grants.map { code($0).with { $0.color = "primary" } }
                }
                if !hosts.isEmpty { Group(L("Can Connect To")) { hosts.map { code($0 == "*" ? L("any site") : $0).with { $0.color = "primary" } } } }
                if !request.prepared.files.isEmpty {
                    Group(L("External Files (Fetched Once, Now)"), note: L("A file without a fixed hash may have been replaced by its site.")) {
                        request.prepared.files.enumerated().map { index, file in
                            Row.card(file.kind, key: "\(index)", detail: file.url, chips: [.init(text: Bytes.string(Int64(file.size)), color: "gray"), .init(text: pin(file), color: file.pin == .none && file.kind != "@icon" ? "orange" : "green")])
                        }
                    }
                }
                if let unsupported = manifest.unsupported, !unsupported.isEmpty { Group(L("Parts Not Used")) { unsupported.map { Row.note($0) } } }
            }
        }
        return page
    }
}

extension FormPage {
    func then(_ use: (FormPage) -> Void) { use(self) }
}

/// Manage Plug-ins: those installed, to update, turn off and remove. Others only show up in a search, or when the user
/// turned on "Show Uninstalled Plug-ins".
@MainActor
@Observable
final class PluginManager {
    @ObservationIgnored private unowned let program: any RowsProgram
    private var search = ""
    private var importError: String?
    /// The offers that are being fetched, and the pictures of those shown.
    private var working: Set<String> = []
    private var pictures: [String: String] = [:]
    @ObservationIgnored private var asked: Set<String> = []
    private var model: AppModel { program.model }

    init(_ program: any RowsProgram) {
        self.program = program
        // Every time it opens, so that revocations reach the app.
        Task { await model.markets.refresh() }
    }

    func end() { program.pageState.marketFocus = nil }

    private var query: String { search.trimmingCharacters(in: .whitespaces) }
    private func matches(_ texts: [String?]) -> Bool { query.isEmpty || texts.contains { $0?.localizedCaseInsensitiveContains(query) == true } }
    /// Whether plug-ins that are not installed belong on the screen now.
    private var looksFurther: Bool { model.showsUninstalled || !query.isEmpty && model.searchesUninstalled }

    var form: Form {
        let installed = model.plugins.plugins.filter { matches($0.manifest.allNames + [$0.manifest.author, $0.manifest.id]) }
        let others = looksFurther ? model.markets.uninstalled.filter { matches($0.entry.allNames + [$0.entry.author, $0.entry.id]) } : []
        let updates = model.markets.updates, failures = model.markets.failures
        var form = Form(L("Manage Plug-ins"), bar: model.markets.allowsUnsigned ? [Action(L("Install Plug-in from Folder or .user.js"), "folder.badge.plus", menu: [
            Action(L("Choose Folder"), "folder") { self.pick(.contents, self.importFolder) }, Action(".user.js", "curlybraces") { self.pick(.file(["js"]), self.importScript) },
        ])] : []) {
            model.markets.focus(program.pageState.marketFocus).map { focus in Group(L("Install Link on a Web Page")) { self.focus(focus) } }
            Group(others.isEmpty ? nil : L("Installed")) { installed.map { row($0, updates[$0.id]) } }
            Group(L("Not Installed")) { others.prefix(200).map(row) }
            Group(note: failures.isEmpty ? nil : failures.map { BuildFlavor.current.canManageSources ? L("\"\($0.name)\": \($0.text)") : $0.text }.joined(separator: "\n")) {
                nothing(installed.isEmpty && others.isEmpty, others.isEmpty).map { Row.note($0) }
                importError.map { Row.note($0, color: "red") }
            }
        }
        form.isList = true
        form.search = .field(nil, search, hint: L("Search Plug-ins")) { self.search = $0 }
        return form
    }

    /// What to say when there is nothing (more) to show.
    private func nothing(_ isEmpty: Bool, _ noneFurther: Bool) -> String? {
        guard !model.markets.loading else { return nil }
        if !query.isEmpty {
            guard isEmpty else { return nil }
            return looksFurther ? L("No matching plug-ins") : L("No installed plug-in matches. Turn on \"Search Uninstalled Plug-ins\" in Settings to find ones you haven't installed")
        }
        guard model.showsUninstalled, noneFurther else { return nil }
        let hasSource = model.markets.sources.contains { $0.isEnabled && !$0.isUnsigned }
        return hasSource ? L("No other plug-ins to install") : L("No source is turned on. Add one or turn one on in Settings -> Sources")
    }

    private func row(_ plugin: InstalledPlugin, _ update: PluginOffer?) -> Row {
        let isOn = model.plugins.isEnabled(plugin.id)
        let row = Row.card(plugin.manifest.name, key: plugin.id, symbol: plugin.symbol, color: "blue", detail: update.map { "\(plugin.manifest.version) \u{2192} \($0.entry.version)" } ?? plugin.manifest.version,
                           chips: plugin.namespace == OfficialSource.unsigned.id ? [.init(text: L("Unsigned"), color: "orange")] : []) { self.program.openSettings(of: plugin) }.with {
            ($0.picture, $0.isPale) = (plugin.picture, !model.plugins.isActive(plugin.id))
            let warnings = [model.markets.revocationMessage(plugin), model.plugins.isIncompatible(plugin.id) ? L("Not supported by this version") : nil].compactMap { $0 }
            if !warnings.isEmpty { $0.more = warnings }
            if let update { offer(update, &$0) }
            if plugin.builtin { $0.value = L("Built-in") } else { $0.switch = (L("Enable \"\(plugin.manifest.name)\""), isOn, { self.model.setEnabled(plugin, $0) }) }
        }
        return plugin.builtin ? row : row.deletes(L("Remove"), asks: program.removal(of: plugin)) { self.model.uninstall(plugin) }
    }

    private func row(_ offer: PluginOffer) -> Row {
        let entry = offer.entry
        return Row.card(entry.name, key: "\(offer.source.id)/\(entry.id)", symbol: "puzzlepiece.extension", color: "blue", detail: entry.summary,
                        chips: entry.releaseChip.map { [.init(text: $0, color: entry.release.matchesSource ? "green" : "orange")] } ?? []).with {
            $0.picture = picture(offer)
            // Someone else's source: said, but small.
            if let source = model.markets.sources.first(where: { $0.id == offer.source.id }), !model.markets.isPreset(source) { $0.aside = L("From \(source.name)") }
            self.offer(offer, &$0)
        }
    }

    private func picture(_ offer: PluginOffer) -> String? {
        let id = "\(offer.source.id)/\(offer.entry.id)/\(offer.entry.icon.map { "\($0)" } ?? "")"
        if asked.insert(id).inserted { Task { if let file = await model.markets.icon(offer) { pictures[id] = file.path } } }
        return pictures[id]
    }

    /// "Install" or "Update": it is fetched and checked, then the user is asked, unless an update wants nothing new.
    private func offer(_ offer: PluginOffer, _ row: inout Row) {
        let entry = offer.entry, installed = model.markets.installed(entry, from: offer.source), id = "\(offer.source.id)/\(entry.id)"
        if !entry.isInstallable { row.value = entry.isDelisted ? L("Delisted") : L("Revoked") } else if !model.markets.isSupported(entry) { row.value = L("Not supported by this version") } else if working.contains(id) {
            row.value = "\u{2026}"
        } else if let installed, MarketEntry.compareVersions(entry.version, installed.manifest.version) != .orderedDescending { row.value = L("Installed") } else {
            row.buttons.append(Action(installed == nil ? L("Install") : L("Update")) {
                self.working.insert(id)
                Task {
                    do {
                        let ready = try await self.model.markets.prepare(entry, from: offer.source)
                        if ready.needsAnswer { self.program.askToInstall(ready) } else {
                            try self.model.markets.finish(ready)
                            self.model.showBanner(L("Updated: \(entry.name) \(entry.version)"))
                        }
                    } catch {
                        // Not a banner: why an update is refused (another author) is worth reading.
                        _ = await self.program.ask(error.marketText, title: L("Not installed"), buttons: [(L("OK"), true)], over: nil)
                    }
                    self.working.remove(id)
                }
            })
        }
    }

    /// What a page's install link points at, or why it cannot be installed.
    private func focus(_ focus: MarketService.Focus) -> [Row] {
        func bad(_ text: String, _ symbol: String = "questionmark.circle", _ color: String? = nil) -> Row { Row.note(text, color: color).with { $0.symbol = symbol } }
        switch focus {
        case .unknownMarket(let list):
            guard BuildFlavor.current.canManageSources else { return [bad(L("Indium SE can't install this plug-in"))] }
            return [bad(L("Source Not Added Yet")), Row.note(list.absoluteString).with { $0.isCode = true },
                    Row.note(L("To install this, first add the source in Settings -> Sources (you'll be asked to confirm its public key), then open the link again."))]
        case .off(let source): return [bad(L("The source \"\(source.name)\" is turned off. Turn it on in Settings -> Sources."))]
        case .loading: return [Row.note(L("Reading..."))]
        case .failed(_, let error): return [bad(error, "exclamationmark.triangle", "red")]
        case .missing(_, let id): return [bad(L("Plug-in \(id) not found"), "exclamationmark.triangle")]
        case .found(let source, let entry):
            let permissions = (try? entry.reviewedPermissions()).map(\.summary) ?? L("(can't be read)")
            return [row(PluginOffer(entry: entry, source: source))] + (entry.description.flatMap { $0.isEmpty ? nil : [Row.note($0)] } ?? [])
                + [Row.card(L("Permissions"), detail: permissions), Row.note(L("Author: \(entry.author) - Version \(entry.version)"))]
        }
    }

    private func pick(_ what: Picked, _ use: @escaping (URL) throws -> Void) {
        importError = nil
        Task {
            do {
                guard let picked = try await program.pick(what) else { return }
                defer { program.release(picked) }
                try use(picked)
            } catch { importError = L("Installation failed: \(error.localizedDescription)") }
        }
    }

    /// An unreviewed plug-in: ours, or a bare Gopeed extension.
    private func importFolder(_ folder: URL) throws {
        let plugin = try model.plugins.install(from: folder, namespace: "local")
        model.showBanner(L("Installed (not reviewed): \(plugin.manifest.name)"))
    }

    /// A `.user.js` the user picked. Its files are fetched, then the user decides.
    private func importScript(_ file: URL) {
        guard file.lastPathComponent.lowercased().hasSuffix(".user.js") else { return importError = L("Only a plug-in folder or a .user.js file can be imported") }
        guard let data = try? Data(contentsOf: file), data.count <= UserscriptSideload.maxScriptBytes, let source = String(data: data, encoding: .utf8) else {
            return importError = L("This .user.js can't be read (it must be UTF-8, at most \(UserscriptSideload.maxScriptBytes >> 20) MB)")
        }
        model.userscriptInstaller.offer(source: source, fileName: file.lastPathComponent)
    }
}
