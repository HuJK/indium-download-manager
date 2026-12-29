import DMCore
import DMMarket
import DMRuntime
import Foundation

/// A plug-in's fields, the same in its settings, in the new-task window and with its tasks (App/UI/PluginSettingsView.swift,
/// `PluginFieldsSection`). The app does not interpret the values.
@MainActor
struct FieldGroups {
    var fields: [PluginField]
    var values: [String: JSONValue]
    var accounts: [PluginAccount] = []
    /// Whether an account field is signed in; nil when the app cannot tell.
    var signedIn: (PluginField) -> Bool? = { _ in nil }
    var onAccount: ((PluginField) -> Void)?
    var onSignOut: ((PluginField) -> Void)?
    /// Those that can't be used now, by their names.
    var disabled: Set<String> = []
    /// The `advanced` ones are shown.
    var showsDetails = false
    var onDetails: () -> Void = {}
    var change: (PluginField, JSONValue) -> Void

    private func value(_ field: PluginField) -> JSONValue? { values[field.name] ?? field.value }

    /// An `advanced` field, unless it is required and still empty.
    private func isFolded(_ field: PluginField) -> Bool {
        guard field.advanced == true else { return false }
        guard field.required == true else { return true }
        return value(field).map { $0 != .null && !$0.displayString.isEmpty } == true
    }

    var groups: [Group] {
        let folded = fields.filter(isFolded)
        var all = fields.filter { !isFolded($0) }.map(group)
        if !folded.isEmpty {
            all.append(Group { Row.button(showsDetails ? L("Hide Details") : L("Show Details (\(count: folded.count))")) { onDetails() }.with { $0.key = "details" } })
            if showsDetails { all += folded.map(group) }
        }
        return all
    }

    private func group(_ field: PluginField) -> Group {
        // Rows that show their own title (switches, menus, buttons, accounts) need no heading.
        let title = [.string, .number, .secret].contains(field.kind) ? field.required == true ? L("\(field.title) (required)") : field.title : nil
        var group = Group(title, note: field.description) {
            row(field).with {
                ($0.key, $0.symbol) = (field.name, title == nil ? field.icon ?? $0.symbol : nil)
                if disabled.contains(field.name) { $0.isEnabled = false }
            }
        }
        if title != nil { group.symbol = field.icon }
        return group
    }

    private func row(_ field: PluginField) -> Row {
        let text = value(field)?.displayString ?? ""
        switch field.kind {
        case .select: return .pick(field.title, (field.options ?? []).map { ($0.value, $0.label) }, value(field) ?? .null) { change(field, $0) }
        case .boolean: return .toggle(field.title, value(field)?.boolValue ?? false) { change(field, .bool($0)) }
        case .secret: return Row.field(nil, text, isSecret: true) { change(field, .string($0)) }.with { $0.says = field.title }
        case .account:
            let account = accounts.first { $0.id == field.account } ?? accounts.first
            return accountRow(account, title: field.title, signedIn: signedIn(field), isEnabled: onAccount != nil && account != nil, { onAccount?(field) }, onSignOut.map { out in { out(field) } })
        case .action: return .button(field.title) { change(field, .bool(true)) }
        case .number: return Row.field(nil, text, keyboard: "number") { change(field, Double($0).map(JSONValue.number) ?? .string($0)) }.with { $0.says = field.title }
        case .link: return .fact(field.title, text)
        case .string: return Row.field(nil, text, lines: 0) { change(field, .string($0)) }.with { $0.says = field.title }
        }
    }
}

/// One account: whether it is signed in, sign in, and clear the login.
@MainActor
func accountRow(_ account: PluginAccount?, title: String, signedIn: Bool?, isEnabled: Bool = true, _ onLogin: @escaping () -> Void, _ onSignOut: (() -> Void)?) -> Row {
    let isIn = signedIn == true
    var more = Action(L("Account Options"), "ellipsis.circle", menu: [Action(L("Sign In Again")) { onLogin() }])
    if let onSignOut { more.menu.append(Action(L("Sign Out (Clear This Site's Login)"), isDangerous: true) { onSignOut() }) }
    return .card(account?.title ?? title, key: account?.id, detail: account?.siteHost, buttons: isIn ? [more] : [Action(L("Sign In"), isEnabled: isEnabled) { onLogin() }]).with { if isIn { $0.value = L("Signed in") } }
}

/// The same fields without headings, for a question (App/UI/PromptPresenter.swift).
@MainActor
func fieldGroups(_ fields: [PluginField], _ values: [String: JSONValue], _ change: @escaping (PluginField, JSONValue) -> Void) -> [Group] {
    FieldGroups(fields: fields, values: values, showsDetails: true, change: change).groups
}

// The words for what a plug-in may do: as App/UI/PluginSettingsView.swift and MarketInstallView.swift have them, which belong
// in Packages/DMApp once those files may change.

extension AreaPermissions {
    /// One line for each kind of permission.
    var summary: String { summary(in: self) }

    /// - Parameter all: what the plug-in may do in all its areas.
    func summary(in all: AreaPermissions) -> String {
        var lines: [String] = []
        if let line = reach { lines.append(line) }
        switch cookies {
        case .read: lines.append(cookiesAdjustable ? L("Read logins (can be changed to managed in settings)") : L("Read logins"))
        case .managed where all.readsCookies: lines.append(L("Read logins (it makes its own connections)"))
        case .managed: lines.append(cookiesAdjustable ? L("Use logins (attached by the app; can be changed to not managed in settings)") : L("Use logins (attached by the app)"))
        case .none: if cookiesAdjustable { lines.append(L("Doesn't touch logins (can be changed to not managed in settings)")) }
        }
        if let web {
            var words: [String] = []
            if web.script != nil { words.append(L("Run code in pages")) }
            if !web.navigate.isEmpty { words.append(web.navigate.contains(HostPattern("*")) ? L("open any site") : L("open \(web.navigate.map(\.raw).joinedAsList())")) }
            if web.sniff?.isEmpty == false { words.append(L("Detect media")) }
            if web.handling(.page) != .off || web.handling(.user) != .off { words.append(L("download files from pages")) }
            if web.leaving != .off { words.append(L("open other apps")) }
            if web.hiddenOnly == true { words.append(L("open only hidden pages")) }
            if !words.isEmpty { lines.append(L("Web pages: \(words.joinedAsList())")) }
        }
        if !sockets.isEmpty { lines.append(L("Sockets: \(sockets.joinedAsList())")) }
        if tasks { lines.append(L("Add download tasks")) }
        // The built-in ones are anybody's.
        let others = engines.filter { !EngineRef.isOwn($0) }
        if !others.isEmpty { lines.append(L("Hand tasks over to other plug-ins' engines: \(others.joinedAsList())")) }
        if storage { lines.append(L("Store data")) }
        return lines.isEmpty ? L("None") : lines.joined(separator: "\n")
    }

    /// A script plug-in's: where its code runs, and what it may do from there.
    var scriptSummary: String {
        var lines = [web?.script == "page" ? L("Runs in the page's own context (can see the page's variables)") : L("Runs in its own context (apart from the page and other scripts)")]
        if let line = reach { lines.append(line) }
        if tasks { lines.append(L("Add download tasks")) }
        if storage { lines.append(L("Store data")) }
        return lines.joined(separator: "\n")
    }

    private var reach: String? {
        network.isEmpty ? nil : network.contains(HostPattern("*")) ? L("Connect to: any site") : L("Connect to: \(network.map(\.raw).joinedAsList())")
    }

    /// `beyond` names permissions as the manifest writes them.
    static func readable(_ line: String) -> String {
        let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let value = parts.count > 1 ? parts[1].replacingOccurrences(of: ", ", with: L(", ")) : "", hosts = value == "*" ? L("any site") : value
        switch parts.first {
        case "network": return L("Connect to: \(hosts)")
        case "cookies": return value == "read" ? L("Read logins") : L("Use logins (attached by the app)")
        case "cookiesAdjustable": return L("Management of logins can be turned off in settings")
        case "web": return L("Browse web pages")
        case "web.navigate": return L("Open sites: \(hosts)")
        case "web.script": return value == "page" ? L("Run code in the page's own context") : L("Run code in pages")
        case "web.sniff": return L("Detect media")
        case "web.openApps": return L("Open other apps")
        case "web.hiddenOnly": return L("Open visible pages")
        case "sockets": return L("Sockets: \(value)")
        case "tasks": return L("Add download tasks")
        case "engines": return L("Hand over to other engines: \(value)")
        case "storage": return L("Store data")
        default: return line
        }
    }
}

extension InstalledRelease {
    var label: String {
        if origin == .build { return L("Built from source") }
        if closedSource { return L("Provided by the author") }
        return matchesSource ? L("Provided by the author, checked against the source code") : L("Provided by the author, not checked against the source code")
    }

    var explanation: String {
        if origin == .build { return L("Built again from the public source code; it's the same file the author signed.") }
        if closedSource { return L("Built by the author without publishing the source code, so nobody else can check what it does.") }
        if let verifiedBy, matchesSource { return L("Built by the author; \(verifiedBy) built it again from the source code and got the same file.") }
        return L("Built by the author; nobody has checked that it matches the source code.")
    }

    /// How the source came by a plug-in, and who signed it.
    @MainActor
    var rows: [Row] {
        [Row.fact(L("Package"), label)] + (closedSource ? [Row.fact(L("Source Code"), L("Not public"))] : []) + [Row.fact(L("Author Signature"), authorFingerprint).with { $0.isCode = true }]
    }
}

extension MarketEntry {
    /// For the list: only what is less than "built from source" needs saying.
    var releaseChip: String? {
        guard release.origin == .prebuilt else { return nil }
        if release.closedSource { return L("Source not public") }
        return release.matchesSource ? L("Source checked") : L("Source not checked")
    }
}

/// What a userscript says about itself: `@antifeature` first.
/// - Parameter open: opens an address in the system's browser.
@MainActor
func userscriptInfo(_ info: UserscriptCompat, _ open: @escaping (URL) -> Void) -> Group? {
    let antifeatures = info.antifeatures ?? []
    guard !antifeatures.isEmpty || info.tags != nil || info.supportURL != nil || info.copyright != nil || info.unwrap == true else { return nil }
    func describe(_ antifeature: String) -> String {
        let parts = antifeature.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        let known = ["ads": L("Shows ads"), "tracking": L("Tracks usage"), "miner": L("Mines cryptocurrency on your device"), "referral-link": L("Adds referral links"),
                     "membership": L("Some features need a paid membership"), "payment": L("Costs money")]
        guard let what = known[parts.first.map { String($0).lowercased() } ?? ""] else { return antifeature }
        return parts.count > 1 ? L("\(what): \(String(parts[1]))") : what
    }
    return Group(L("About the Script"), note: antifeatures.isEmpty ? nil : L("Stated by the script's author.")) {
        antifeatures.map { Row.note(describe($0), color: "orange").with { $0.symbol = "exclamationmark.triangle" } }
        info.tags.map { Row.fact(L("Tags"), $0.joinedAsList()) }
        if let support = info.supportURL.flatMap(URL.init(string:)), ["http", "https"].contains(support.scheme?.lowercased() ?? "") { Row.button(L("Report a Problem")) { open(support) } }
        info.copyright.map { Row.fact(L("Copyright"), $0) }
        if info.unwrap == true { Row.note(L("Runs directly in the page (`@unwrap`) and can't use GM_* functions.")) }
    }
}
