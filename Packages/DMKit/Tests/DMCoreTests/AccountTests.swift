import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

/// Accounts (plan sections 1.7 and 9): when the plugin's website data shows the user signed in.
final class AccountTests: XCTestCase {
    private func cookie(_ name: String, _ domain: String, value: String = "v", expires: Date? = nil) -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: "/"]
        if let expires { properties[.expires] = expires }
        return HTTPCookie(properties: properties)!
    }

    func testTheDoneCookieRule() {
        XCTAssertEqual(PluginAccount(id: "a", doneWhenCookie: "session").doneCookie?.name, "session")
        XCTAssertNil(PluginAccount(id: "a", doneWhenCookie: "session").doneCookie?.host)
        let hosted = PluginAccount(id: "a", doneWhenCookie: "Example.com:sid").doneCookie
        XCTAssertEqual(hosted?.host, "example.com")
        XCTAssertEqual(hosted?.name, "sid")
        XCTAssertNil(PluginAccount(id: "a", doneWhenCookie: " ").doneCookie)
        XCTAssertNil(PluginAccount(id: "a", doneWhenCookie: "example.com:").doneCookie)
    }

    func testSignedInWhenTheCookieOfTheSiteIsThere() {
        let account = PluginAccount(id: "site", start: "https://accounts.example.com/login", doneWhenCookie: "session")
        XCTAssertEqual(account.siteHost, "accounts.example.com")
        XCTAssertEqual(account.isSignedIn(cookies: []), false)
        XCTAssertEqual(account.isSignedIn(cookies: [cookie("other", ".example.com")]), false)
        XCTAssertEqual(account.isSignedIn(cookies: [cookie("session", ".example.com")]), true, "a parent domain counts")
        XCTAssertEqual(account.isSignedIn(cookies: [cookie("session", "www.example.com")]), true, "so does a sibling")
        XCTAssertEqual(account.isSignedIn(cookies: [cookie("session", "example.org")]), false)
        XCTAssertEqual(account.isSignedIn(cookies: [cookie("session", ".example.com", value: "")]), false)
        XCTAssertEqual(account.isSignedIn(cookies: [cookie("session", ".example.com", expires: Date(timeIntervalSinceNow: -60))]), false)

        // Without a rule the app cannot tell.
        XCTAssertNil(PluginAccount(id: "x", start: "https://example.com/").isSignedIn(cookies: [cookie("session", "example.com")]))
        // A rule with a host does not need a start page.
        let hosted = PluginAccount(id: "y", doneWhenCookie: "fanbox.cc:FANBOXSESSID")
        XCTAssertEqual(hosted.isSignedIn(cookies: [cookie("FANBOXSESSID", ".fanbox.cc")]), true)
        XCTAssertTrue(hosted.owns(cookie("p_ab_id", ".fanbox.cc")))
        XCTAssertFalse(hosted.owns(cookie("p_ab_id", ".pixiv.net")))
    }

    func testSitesFollowCountryCodeSecondLevels() {
        XCTAssertTrue(PluginAccount.sameSite(".example.co.uk", "login.example.co.uk"))
        XCTAssertFalse(PluginAccount.sameSite("a.co.uk", "b.co.uk"))
        XCTAssertTrue(PluginAccount.sameSite("shop.example.com.tw", ".example.com.tw"))
        XCTAssertTrue(PluginAccount.sameSite("127.0.0.1", "127.0.0.1"))
        XCTAssertFalse(PluginAccount.sameSite("127.0.0.1", "10.0.0.1"))
        XCTAssertFalse(PluginAccount.sameSite("example.com", "example.org"))
    }

    func testRequiredAccountsAndTheAccountByID() throws {
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data("""
        { "id": "p", "name": "P", "version": "1", "type": "task",
          "settings": [ { "name": "login", "title": "Account", "type": "account", "account": "b", "required": true },
                        { "name": "other", "title": "Another", "type": "account", "account": "a" } ],
          "accounts": [ { "id": "a", "type": "web", "start": "https://a.example/" },
                        { "id": "b", "type": "web", "start": "https://b.example/", "doneWhenCookie": "s" } ] }
        """.utf8))
        XCTAssertEqual(manifest.requiredAccountFields.map(\.name), ["login"])
        XCTAssertEqual(manifest.account("b")?.start, "https://b.example/")
        XCTAssertEqual(manifest.account(nil)?.id, "a", "nil is the first account")
        XCTAssertEqual(manifest.account("missing")?.id, "a")
    }

    func testTheNeedsUserErrorSaysWhatIsMissing() {
        XCTAssertEqual(PluginNeedsUser(pluginID: "p", pluginName: "Site", kind: .login(nil)).localizedDescription, "\"Site\" needs you to sign in")
        XCTAssertEqual(PluginNeedsUser(pluginID: "p", pluginName: "Site", kind: .settings).localizedDescription, "\"Site\" needs to be set up")
        XCTAssertEqual(PluginNeedsUser(pluginID: "p", pluginName: "Site", kind: .settings, message: "Fill in the API key first").localizedDescription,
                       "Fill in the API key first")
    }
}
