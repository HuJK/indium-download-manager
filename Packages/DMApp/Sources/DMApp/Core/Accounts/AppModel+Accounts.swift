import Foundation
import DMCore
import DMWeb

// Accounts (plan sections 1.7 and 9): whether a plugin's sites are signed in, the login window's
// requests, signing out. The cookies stay in the plugin's own website data.

/// The login window for one account; `onSignedIn` runs after the user signed in (retry a line,
/// for instance). Tasks that waited for this account go on by themselves.
struct LoginRequest: Identifiable {
    let id = UUID()
    let plugin: InstalledPlugin
    let account: PluginAccount
    var onSignedIn: (@MainActor () -> Void)?
}

extension AppModel {
    /// The plugin's website data: its browser, pages, login window and Gopeed web views use it.
    func webProfile(for pluginID: String) -> any WebProfile {
        if let profile = webProfiles[pluginID] { return profile }
        let profile = web.profile(plugins.webDataStoreID(for: pluginID))
        webProfiles[pluginID] = profile
        // Plugins that download or sniff in their pages go through the local proxy (plan section 10).
        if let plugin = plugins.plugin(pluginID) { webProxy.attach(profile, plugin: plugin) }
        return profile
    }

    /// The plugin's login data as DMKit sees it: the cookies of its website data, and those the
    /// local proxy keeps for it (`PluginCookieJar`).
    func cookieJar(for pluginID: String) -> CookieJar { pluginCookieJar(for: pluginID) }

    func pluginCookieJar(for pluginID: String) -> PluginCookieJar {
        if let jar = cookieJars[pluginID] as? PluginCookieJar { return jar }
        // (Removed, it has no website data any more: a program that ends late would make some.)
        let jar = PluginCookieJar(profile: { [weak self] in self.flatMap { $0.plugins.plugin(pluginID) == nil ? nil : $0.webProfile(for: pluginID) } }, vault: plugins.plugin(pluginID).flatMap { webProxy.vault(for: $0) })
        cookieJars[pluginID] = jar
        return jar
    }

    /// The user's custody switch for a plugin that allows one (plan section 9): the registry reads
    /// the plugin again with the chosen mode, and the proxy moves the HttpOnly cookies to its keeper
    /// or back to WebKit.
    func setCookieCustody(_ custody: Bool?, for plugin: InstalledPlugin) {
        plugins.setCookieCustody(custody, for: plugin.id)
        cookieJars[plugin.id] = nil
        guard let updated = plugins.plugin(plugin.id) else { return }
        if let profile = webProfiles[plugin.id] { webProxy.attach(profile, plugin: updated) }
        // Nothing in the pages knows the mode: the open browser keeps its tabs.
        existingBrowser(for: plugin.id)?.loginModeChanged(updated)
        shell.updated(updated)
    }

    private func accountKey(_ pluginID: String, _ account: PluginAccount) -> String { pluginID + "/" + account.id }

    /// True or false once read; nil when unknown (not read yet, or no `doneWhenCookie`).
    func isSignedIn(_ plugin: InstalledPlugin, _ account: PluginAccount) -> Bool? {
        accountStates[accountKey(plugin.id, account)]
    }

    /// The login window for an `account` field (or the plugin's first account).
    func loginRequest(_ plugin: InstalledPlugin, account id: String?, onSignedIn: (@MainActor () -> Void)? = nil) -> LoginRequest? {
        guard let account = plugin.manifest.account(id) else { return nil }
        return LoginRequest(plugin: plugin, account: account, onSignedIn: onSignedIn)
    }

    /// Reads the plugin's cookies again for each of its accounts.
    func refreshAccounts(_ plugin: InstalledPlugin) async {
        guard let accounts = plugin.manifest.accounts, !accounts.isEmpty else { return }
        let cookies = await cookieJar(for: plugin.id).allCookies()
        for account in accounts {
            accountStates[accountKey(plugin.id, account)] = account.isSignedIn(cookies: cookies)
        }
    }

    func refreshAllAccounts() async {
        for plugin in plugins.plugins where plugin.manifest.accounts?.isEmpty == false {
            await refreshAccounts(plugin)
        }
    }

    /// Required `account` fields that are known not to be signed in: the plugin "Sign-In Needed".
    func accountsNeedingLogin(_ plugin: InstalledPlugin) -> [PluginField] {
        plugin.manifest.requiredAccountFields.filter { field in
            guard let account = plugin.manifest.account(field.account) else { return false }
            return isSignedIn(plugin, account) == false
        }
    }

    /// The login window finished (the cookie appeared, or the user closed it when the plugin
    /// declared no cookie to watch): remember it and let waiting tasks go on.
    func accountSignedIn(_ plugin: InstalledPlugin, _ account: PluginAccount, known: Bool) {
        if known { accountStates[accountKey(plugin.id, account)] = true }
        let resumed = coordinator.resumeAfterLogin(pluginID: plugin.id, account: account.id)
        let name = account.title ?? plugin.manifest.name
        showBanner(resumed > 0 ? L("Signed in to \"\(name)\". Tasks continuing: \(resumed)") : L("Signed in to \"\(name)\""), about: plugin.id)
    }

    /// Signs out of one account: removes its site's cookies from the plugin's website data.
    func signOut(_ plugin: InstalledPlugin, _ account: PluginAccount) async {
        let jar = cookieJar(for: plugin.id)
        for cookie in await jar.allCookies() where account.owns(cookie) {
            await jar.deleteCookie(cookie)
        }
        await refreshAccounts(plugin)
        showBanner(L("Signed out of \"\(account.title ?? plugin.manifest.name)\""), about: plugin.id)
    }
}
