import SwiftUI
import DMCore

/// The app's standard settings page for a plugin (plan section 6): its declared `settings` fields,
/// the on/off switch, what it may do, and its log.
struct PluginSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let plugin: InstalledPlugin
    @State private var login: LoginRequest?
    #if !STORE_BUILD
    /// A newer side-loaded version that asks for more, open for review (here: a sheet inside the form is lost).
    @State private var reviewing: UserscriptInstallRequest?
    #endif

    var body: some View {
        NavigationStack {
            Form {
                if let warning = model.markets.revocationMessage(plugin) {
                    Section {
                        Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    } footer: {
                        Text("這個版本不能再安裝；已經裝好的照常可以用。要不要繼續用、停用或刪除，由你決定。")
                    }
                }
                if !plugin.builtin {
                    Section {
                        Toggle("啟用", isOn: Binding(get: { model.plugins.isEnabled(plugin.id) },
                                                     set: { on in
                                                         // Turned off: its task handles go (plan section 7).
                                                         if !on { model.coordinator.releaseHandles(of: plugin.id) }
                                                         model.plugins.setEnabled(plugin.id, on)
                                                     }))
                    } footer: {
                        Text(plugin.manifest.type == .script
                             ? "停用後不會在任何瀏覽器裡跑，「腳本」選單也不列出它。"
                             : "停用的插件不解析連結，它的引擎也不接新任務；已加入的任務等它重新啟用。")
                    }
                }
                let missing = model.plugins.missingSettings(for: plugin.id)
                let logins = model.accountsNeedingLogin(plugin)
                if !missing.isEmpty || !logins.isEmpty {
                    Section {
                        if !missing.isEmpty {
                            Label("還要填：\(missing.map(\.title).joined(separator: "、"))", systemImage: "exclamationmark.circle")
                                .foregroundStyle(.orange)
                        }
                        if !logins.isEmpty {
                            Label("還要登入：\(logins.map(\.title).joined(separator: "、"))", systemImage: "person.crop.circle.badge.exclamationmark")
                                .foregroundStyle(.orange)
                        }
                    }
                }
                PluginFieldsSection(fields: plugin.manifest.fields(.settings),
                                    values: model.plugins.settingValues(for: plugin.id),
                                    accounts: plugin.manifest.accounts ?? [],
                                    signedIn: { field in
                                        plugin.manifest.account(field.account).flatMap { model.isSignedIn(plugin, $0) }
                                    },
                                    onAccount: { field in login = model.loginRequest(plugin, account: field.account) },
                                    onSignOut: { field in
                                        guard let account = plugin.manifest.account(field.account) else { return }
                                        Task { await model.signOut(plugin, account) }
                                    }) { field, value in
                    model.plugins.setSetting(field.name, value: value, for: plugin.id)
                }
                // Declared accounts that no `account` field shows: the user can still sign in and
                // clear the login here (plan section 1.7: 「清除登入」 is on the plugin's page).
                let fieldAccounts = Set(plugin.manifest.fields(.settings).filter { $0.kind == .account }
                    .compactMap { plugin.manifest.account($0.account)?.id })
                let otherAccounts = (plugin.manifest.accounts ?? []).filter { !fieldAccounts.contains($0.id) }
                if !otherAccounts.isEmpty {
                    Section("登入") {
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
                    Section("不支援的功能") {
                        ForEach(unsupported, id: \.self) { Text($0) }
                    }
                }
                if plugin.manifest.showsWebsites {
                    BrowserPreferencesSection(plugin: plugin)
                }
                if plugin.manifest.operation?.browser?.attach != nil {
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
                    LabeledContent("更新源", value: source.name + (source.isEnabled ? "" : "（已停用）"))
                }
                #endif
                if let release = model.markets.installedRelease(plugin.id) {
                    Section {
                        ReleaseRows(release: release)
                    } header: {
                        Text("來源")
                    } footer: {
                        Text(release.explanation + "之後的更新要是同一位作者簽的才會裝。")
                    }
                }
                // The user's custody choice changes the manifest the app uses: show the current one.
                PermissionsSection(manifest: model.plugins.plugin(plugin.id)?.manifest ?? plugin.manifest)
                Section {
                    NavigationLink("紀錄") { PluginLogView(plugin: plugin) }
                    LabeledContent("版本", value: plugin.manifest.version)
                    if let author = plugin.manifest.author { LabeledContent("作者", value: author) }
                    if let homepage = plugin.manifest.homepage, let url = URL(string: homepage) {
                        Link("首頁", destination: url)
                    }
                }
            }
            .navigationTitle(plugin.manifest.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .sheet(item: $login) { LoginView(request: $0).environment(model) }
            #if !STORE_BUILD
            .sheet(item: $reviewing) { UserscriptInstallView(request: $0).environment(model) }
            #endif
            .task { await model.refreshAccounts(plugin) }
        }
    }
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
                Text("已登入").foregroundStyle(.secondary)
                Menu {
                    Button("重新登入", action: onLogin)
                    Button("登出（清除這個網站的登入）", role: .destructive, action: onSignOut)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("帳號選項")
            } else {
                Button("登入", action: onLogin).buttonStyle(.borderless)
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
    let onChange: (PluginField, JSONValue) -> Void
    @State private var edited: [String: JSONValue] = [:]
    @State private var showsDetails = false

    var body: some View {
        let folded = fields.filter(isFolded)
        ForEach(fields.filter { !isFolded($0) }) { section($0) }
        if !folded.isEmpty {
            Section {
                Button(showsDetails ? "隱藏詳細資料" : "顯示詳細資料（\(folded.count)）") {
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
            row(field)
        } header: {
            // Rows that show their own title (switches, menus, buttons, accounts) need no header.
            if [.string, .number, .secret].contains(field.kind) { Text(field.title + (field.required == true ? "（必填）" : "")) }
        } footer: {
            if let d = field.description { Text(d) }
        }
    }

    private func value(_ field: PluginField) -> JSONValue? { edited[field.name] ?? values[field.name] ?? field.value }

    private func set(_ field: PluginField, _ value: JSONValue) {
        edited[field.name] = value
        onChange(field, value)
    }

    @ViewBuilder
    private func row(_ field: PluginField) -> some View {
        switch field.kind {
        case .select:
            Picker(field.title, selection: Binding(get: { value(field) ?? .null }, set: { set(field, $0) })) {
                ForEach(field.options ?? [], id: \.value) { Text($0.label).tag($0.value) }
            }
        case .boolean:
            Toggle(field.title, isOn: Binding(
                get: { if case .bool(let b) = value(field) { return b } else { return false } },
                set: { set(field, .bool($0)) }))
        case .secret:
            SecureField(field.title, text: Binding(
                get: { value(field)?.displayString ?? "" },
                set: { set(field, .string($0)) }))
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
                    Text("已登入").foregroundStyle(.secondary)
                    Menu {
                        Button("重新登入") { onAccount?(field) }
                        if onSignOut != nil {
                            Button("登出（清除這個網站的登入）", role: .destructive) { onSignOut?(field) }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("帳號選項")
                } else {
                    Button("登入") { onAccount?(field) }
                        .buttonStyle(.borderless)
                        .disabled(onAccount == nil || account == nil)
                }
            }
        case .action:
            Button(field.title) { set(field, .bool(true)) }
        case .number:
            TextField(field.title, text: Binding(
                get: { value(field)?.displayString ?? "" },
                set: { set(field, Double($0).map(JSONValue.number) ?? .string($0)) }))
            .keyboardType(.decimalPad)
        case .string:
            TextField(field.title, text: Binding(
                get: { value(field)?.displayString ?? "" },
                set: { set(field, .string($0)) }), axis: .vertical)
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
        let areas: [(String, PluginArea)] = [("操作邏輯", manifest.operation), ("引擎", manifest.engine),
                                             ("執行環境", manifest.runtime)].compactMap { name, area in
            area.map { (name, $0) }
        }
        if !areas.isEmpty {
            Section("權限") {
                ForEach(areas, id: \.0) { name, area in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(manifest.type == .script ? "腳本" : name).font(.subheadline.weight(.medium))
                        Text(manifest.type == .script ? area.permissions.scriptSummary : area.permissions.summary)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

/// The plugin's recent log lines (its own logger output and engine errors).
private struct PluginLogView: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin

    var body: some View {
        let lines = model.plugins.logLines(plugin.id)
        List {
            if lines.isEmpty {
                Text("沒有紀錄").foregroundStyle(.secondary)
            }
            ForEach(Array(lines.enumerated().reversed()), id: \.offset) { _, line in
                Text(line).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .navigationTitle("紀錄")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("清除") { model.plugins.clearLog(plugin.id) }.disabled(lines.isEmpty)
            }
            ToolbarItem(placement: .secondaryAction) {
                ShareLink(item: lines.joined(separator: "\n"))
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
            Toggle("託管登入資料", isOn: Binding(get: { current.cookieCustody }, set: { on in
                model.setCookieCustody(on == byDefault ? nil : on, for: current)
            }))
        } header: {
            Text("登入資料")
        } footer: {
            Text("開著時，網站設的 HttpOnly cookie 由本機代理保管，送出請求時才附上；網頁、插件的程式和腳本（包括使用者腳本的 GM_cookie）都讀不到。關掉時全部留在瀏覽器裡，腳本讀得到全部 cookie。這個插件預設\(byDefault ? "託管" : "不託管")。")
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
            Button("清除網站資料與登入", role: .destructive) { askingToClear = true }
                .confirmationDialog("清除「\(plugin.manifest.name)」的 cookie、登入和快取？", isPresented: $askingToClear,
                                    titleVisibility: .visible) {
                    Button("清除", role: .destructive) {
                        Task { await model.browser(for: plugin).clearWebsiteData() }
                    }
                }
        } header: {
            Text(plugin.manifest.website == nil ? "瀏覽器" : "網站")
        } footer: {
            Text("網頁裡的下載都會先打開新增下載視窗，看過再下載；按「取消」交回網頁。網站資料只屬於這個插件，其他插件和 Safari 看不到。")
        }
    }
}

extension AreaPermissions {
    /// One line per kind of permission, for the settings page and the market's install link.
    var summary: String {
        let p = self
        var lines: [String] = []
        if !p.network.isEmpty {
            lines.append(p.network.contains(HostPattern("*")) ? "連線：任何網站" : "連線：" + p.network.map(\.raw).joined(separator: "、"))
        }
        switch p.cookies {
        case .read: lines.append(p.cookiesAdjustable ? "讀取登入資料（可以在設定改成託管）" : "讀取登入資料")
        case .managed: lines.append(p.cookiesAdjustable ? "使用登入資料（由 app 附上；可以在設定改成不託管）" : "使用登入資料（由 app 附上）")
        case .none: if p.cookiesAdjustable { lines.append("不碰登入資料（可以在設定改成不託管）") }
        }
        if let web = p.web {
            var w: [String] = []
            if web.script != nil { w.append("在網頁裡執行程式") }
            if !web.navigate.isEmpty {
                w.append(web.navigate.contains(HostPattern("*")) ? "開啟任何網站" : "開啟 " + web.navigate.map(\.raw).joined(separator: "、"))
            }
            if web.sniff?.isEmpty == false { w.append("偵測媒體") }
            if web.handling(.page) != .off || web.handling(.user) != .off { w.append("下載網頁裡的檔案") }
            if web.hiddenOnly == true { w.append("只開不顯示的頁面") }
            if !w.isEmpty { lines.append("網頁：" + w.joined(separator: "、")) }
        }
        if p.transfers { lines.append("在背景下載它指定的任何網址") }
        if !p.sockets.isEmpty { lines.append("通訊端：" + p.sockets.joined(separator: "、")) }
        if p.tasks { lines.append("加入下載任務") }
        if p.storage { lines.append("儲存資料") }
        return lines.isEmpty ? "沒有" : lines.joined(separator: "\n")
    }

    /// A script plugin's (plan section 14): where its code runs, and what it may do from there. Pages,
    /// downloads and sign-ins are the host browser's, so they are not listed.
    var scriptSummary: String {
        var lines = [web?.script == "page" ? "在網頁自己的環境執行（看得到網頁的變數）" : "在自己的環境執行（和網頁、其他腳本分開）"]
        if !network.isEmpty {
            lines.append(network.contains(HostPattern("*")) ? "連線：任何網站" : "連線：" + network.map(\.raw).joined(separator: "、"))
        }
        if tasks { lines.append("加入下載任務") }
        if storage { lines.append("儲存資料") }
        return lines.joined(separator: "\n")
    }
}

/// A host browser's script plugins (plan section 14): what it lets in, and the same ticks as its
/// 「腳本」 menu, for every page.
private struct AttachedScriptsSection: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin

    var body: some View {
        let browser = model.browser(for: plugin)
        let _ = browser.scriptsVersion
        let scripts = browser.attachableScripts
        Section {
            if scripts.isEmpty {
                Text("還沒有安裝這個瀏覽器開放的腳本").foregroundStyle(.secondary)
            }
            ForEach(scripts) { script in
                Toggle(isOn: Binding(get: { browser.isOn(script) }, set: { browser.setScript(script, on: $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(script.plugin.manifest.name)
                        Text(script.revoked ? (model.markets.revocationMessage(script.plugin) ?? "已下架")
                                            : (script.mode == .auto ? "自動載入" : "勾選後載入"))
                            .font(.caption).foregroundStyle(script.revoked ? .red : .secondary)
                    }
                }
            }
        } header: {
            Text("腳本")
        } footer: {
            Text("這個瀏覽器開放：\(policy)。勾選的腳本看得到這個瀏覽器裡的網頁，包括登入後的內容。")
        }
    }

    private var policy: String {
        guard let attach = plugin.manifest.operation?.browser?.attach else { return "無" }
        func describe(_ list: AttachList?) -> String? {
            switch list {
            case .none: return nil
            case .all?: return "全部腳本"
            case .only(let ids)?: return ids.joined(separator: "、")
            }
        }
        var parts: [String] = []
        if let auto = describe(attach.auto) { parts.append("\(auto)（自動載入）") }
        if let manual = describe(attach.manual) { parts.append("\(manual)（勾選後載入）") }
        return parts.isEmpty ? "無" : parts.joined(separator: "；")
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
            guard let mode = host.manifest.operation?.browser?.attach?.mode(for: plugin.id) else { return nil }
            return (host, mode)
        }
        Section {
            ForEach(rules, id: \.self) { Text($0).font(.caption.monospaced()) }
            ForEach(excluded, id: \.self) { rule in
                LabeledContent { Text(rule).font(.caption.monospaced()) } label: { Text("排除").font(.caption) }
            }
        } header: {
            Text("適用的網頁")
        }
        Section {
            if hosts.isEmpty {
                Text("目前沒有開放它的瀏覽器").foregroundStyle(.secondary)
            }
            ForEach(hosts, id: \.0.id) { host, mode in
                LabeledContent(host.manifest.name, value: mode == .auto ? "自動載入" : "勾選後載入")
            }
        } header: {
            Text("可以在這些瀏覽器跑")
        } footer: {
            Text("附加腳本沒有自己的瀏覽器，只在開放它的插件瀏覽器裡跑。要不要開放由那個插件決定；勾選在瀏覽器的「腳本」選單。")
        }
    }
}


/// What a userscript says about itself (plan section 14, 對齊官方 Tampermonkey): `@antifeature`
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
                HStack { ProgressView(); Text("正在檢查…").foregroundStyle(.secondary) }
            } else {
                Button("檢查更新") { installer.checkUpdate(plugin) }
                    .disabled(urls == nil)
            }
            if let result = installer.results[plugin.id] { Text(result).font(.callout).foregroundStyle(.secondary) }
            if let update = installer.pending[plugin.id] {
                Button("看新版 \(update.manifest.version) 要的權限") { reviewing = update }
            }
        } header: {
            Text("更新")
        } footer: {
            if let urls {
                Text("從 \(urls.check.host ?? urls.check.absoluteString) 檢查。權限沒變就直接更新，多要權限時會先問你。")
            } else {
                Text("這個腳本沒有更新網址（@updateURL、@downloadURL），也不是從網址安裝的。")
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
                if let tags = info.tags { LabeledContent("標籤", value: tags.joined(separator: "、")) }
                if let support = info.supportURL.flatMap(URL.init(string:)), ["http", "https"].contains(support.scheme?.lowercased() ?? "") {
                    Link("回報問題", destination: support)
                }
                if let copyright = info.copyright { LabeledContent("版權", value: copyright) }
                if info.unwrap == true { Text("直接放進網頁執行（`@unwrap`），不能用 GM_* 功能。").font(.footnote) }
            } header: {
                Text("腳本說明")
            } footer: {
                if !antifeatures.isEmpty { Text("這些是腳本作者自己標的。") }
            }
        }
    }

    /// `ads …`, `tracking …`, `miner …` (and anything else as written).
    static func describe(_ antifeature: String) -> String {
        let parts = antifeature.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        let kind = parts.first.map { String($0).lowercased() } ?? ""
        let reason = parts.count > 1 ? "：" + parts[1] : ""
        switch kind {
        case "ads": return "會顯示廣告" + reason
        case "tracking": return "會追蹤使用情況" + reason
        case "miner": return "會用裝置挖礦" + reason
        case "referral-link": return "會加推薦連結" + reason
        case "membership": return "部分功能要付費會員" + reason
        case "payment": return "要付費" + reason
        default: return antifeature
        }
    }
}
