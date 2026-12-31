import AppKit
import DMCore
import XCTest
@testable import Indium

/// Goes through the Mac's windows as a user does. The pages are those of a local server (`INDIUM_SITE`).
@MainActor
final class WindowTests: XCTestCase {
    private var model: AppModel { .shared }
    private var shell: DesktopShell { Stage.shell }

    override func setUp() async throws {
        continueAfterFailure = false
        try Stage.requireOwnHome()
        try await Stage.until("the main window") { Stage.main != nil }
        for task in model.store.tasks { model.delete(task.id, deleteFiles: true) }
        shell.page = .downloads(.all)
        shell.showsDetails = true
    }

    private func site(_ path: String) throws -> URL {
        let site = try XCTUnwrap(ProcessInfo.processInfo.environment["INDIUM_SITE"].flatMap(URL.init(string:)), "no test server")
        return try XCTUnwrap(URL(string: path, relativeTo: site)?.absoluteURL)
    }

    /// The new-task window over a window, filled in; it is confirmed.
    private func confirm(in overlay: Overlay, over window: NSWindow?, _ shot: String) async throws {
        try await Stage.until("the new-task window") { window?.attachedSheet != nil }
        try await Stage.rest(1)
        try await Stage.shoot(window?.attachedSheet, shot)
        try await Stage.click(L("Download"), in: window?.attachedSheet)
        try await Stage.until("the new-task window goes") { overlay.newTask == nil && window?.attachedSheet == nil }
    }

    /// Rows that go while they are on screen.
    func testRemoving() async throws {
        for name in ["a", "b", "c"] {
            shell.overlay.present(NewTaskRequest(subject: .links(try site("file.bin?" + name).absoluteString)))
            try await confirm(in: shell.overlay, over: Stage.main, "newtask")
        }
        try await Stage.until("three files") { self.model.store.tasks.count { $0.state == .completed } == 3 }
        shell.picked = [model.store.tasks[1].id]
        try await Stage.rest()
        for task in model.store.tasks {
            model.delete(task.id, deleteFiles: true)
            try await Stage.rest(0.3)
        }
        XCTAssertTrue(model.store.tasks.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: model.layout.downloadsRoot.path).filter { !$0.hasPrefix(".") }, [])
    }

    /// What the menu bar does with the picked task.
    func testMenus() async throws {
        shell.overlay.present(NewTaskRequest(subject: .links(try site("slow.bin").absoluteString)))
        try await confirm(in: shell.overlay, over: Stage.main, "newtask")
        let id = try XCTUnwrap(model.store.tasks.first?.id)
        func state() -> TaskState? { model.store.task(id)?.state }
        try await Stage.until("it downloads") { (self.model.store.task(id)?.receivedBytes ?? 0) > 0 }
        shell.picked = [id]
        try await Stage.rest(1.5)
        try await Stage.shoot(Stage.main, "downloading")
        try await Stage.choose(L("Downloads"), L("Pause"))
        try await Stage.until("it is paused") { state() == .paused }
        try await Stage.rest(0.3)
        try await Stage.choose(L("Downloads"), L("Resume"))
        try await Stage.until("it goes on") { state() == .downloading }
        // Quitting asks first; "Cancel" leaves everything as it is.
        let answer = Timer(timeInterval: 0.2, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard let question = NSApp.modalWindow else { return }
                timer.invalidate()
                try? Stage.answer(L("Cancel"), in: question)
            }
        }
        RunLoop.main.add(answer, forMode: .modalPanel)
        XCTAssertEqual((NSApp.delegate as? AppDelegate ?? AppDelegate()).applicationShouldTerminate(NSApp), .terminateCancel)
        XCTAssertEqual(state(), .downloading)
        try await Stage.choose(L("Downloads"), L("Remove Task and Files"))
        try await Stage.until("the question") { Stage.main?.attachedSheet != nil }
        try await Stage.rest(0.4)
        try Stage.answer(L("Remove Task and Files"), in: Stage.main?.attachedSheet)
        try await Stage.until("it is gone") { self.model.store.task(id) == nil }
    }

    func testPages() async throws {
        shell.page = .plugins
        try await Stage.rest()
        try await Stage.shoot(Stage.main, "plugins")
        try await Stage.click(L("Manage"), in: Stage.main)
        try await Stage.rest(3)
        try await Stage.shoot(Stage.main, "manage")
    }

    func testSettings() async throws {
        AppDelegate.windows.showSettings()
        try await Stage.until("the settings") { Stage.windows.contains { $0 !== Stage.main } }
        let settings = Stage.windows.first { $0 !== Stage.main }
        for (page, name) in [(SettingsPage.general, "general"), (.firewall, "firewall"), (.sources, "sources"), (.log, "log"), (.about, "about"), (.plugin("builtin/libtorrent"), "plugin")] {
            shell.settingsPage = page
            try await Stage.rest()
            try await Stage.shoot(settings, "settings-" + name)
        }
        settings?.close()
    }

    /// A plug-in that is removed while its page in the settings and its own window are open.
    func testRemovedPluginLeavesNothingOpen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("leaving-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{ "id": "leaving", "name": "Leaving", "version": "1", "type": "task", "operation": { "env": "js", "entry": "o.js", "pages": [{ "id": "main", "title": "Leaving", "entry": "index.html" }], "permissions": {} }, "settings": [{ "name": "word", "title": "Word", "type": "string" }] }"#.utf8)
            .write(to: folder.appendingPathComponent("plugin.json"))
        try Data("<p>Hello</p>".utf8).write(to: folder.appendingPathComponent("index.html"))
        try Data("indium.http = null;".utf8).write(to: folder.appendingPathComponent("o.js"))
        let plugin = try model.plugins.install(from: folder, namespace: OfficialSource.unsigned.id)
        defer { if model.plugins.plugin(plugin.id) != nil { model.uninstall(plugin) } }
        let before = Set(Stage.windows)
        shell.show(plugin)
        try await Stage.until("its window") { Stage.windows.contains { !before.contains($0) && $0.isVisible } }
        AppDelegate.windows.showSettings()
        shell.settingsPage = .plugin(plugin.id)
        shell.pages.settingsDrafts[plugin.id] = ["word": .string("typed")]
        try await Stage.rest(1)
        let own = Stage.windows.first { !before.contains($0) && $0.title == "Leaving" && shell.isShowing(plugin.id) }
        XCTAssertNotNil(own)
        model.uninstall(plugin)
        try await Stage.rest(1)
        XCTAssertEqual(shell.settingsPage, .general)
        XCTAssertNil(shell.pages.settingsDrafts[plugin.id])
        XCTAssertFalse(shell.isShowing(plugin.id))
        XCTAssertFalse(own?.isVisible ?? false, "its window stays, with nothing in it")
        Stage.windows.first { $0 !== Stage.main }?.close()
    }

    /// Its folder with what it kept, and its browser, are gone and stay gone: a page that is still on its way out asks for both.
    func testNothingOfARemovedPluginIsMadeAnew() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("browsing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{ "id": "browsing", "name": "Browsing", "version": "1", "type": "task", "operation": { "env": "js", "entry": "o.js", "browser": { "title": "Browser", "home": "about:blank", "attach": { "manual": "*" } }, "permissions": { "web": { "navigate": ["*"] }, "storage": true } } }"#.utf8)
            .write(to: folder.appendingPathComponent("plugin.json"))
        try Data("indium.storage.set('token', 's3cret'); console.log('here');".utf8).write(to: folder.appendingPathComponent("o.js"))
        let plugin = try model.plugins.install(from: folder, namespace: OfficialSource.unsigned.id), state = model.plugins.stateFile("", for: plugin.id)
        defer { if model.plugins.plugin(plugin.id) != nil { model.uninstall(plugin) } }
        shell.show(plugin)
        try await Stage.until("its browser, and what it keeps") {
            self.model.existingBrowser(for: plugin.id) != nil && FileManager.default.fileExists(atPath: state.appendingPathComponent("storage.json").path)
        }
        AppDelegate.windows.showSettings()
        shell.settingsPage = .plugin(plugin.id)
        try await Stage.rest(1)
        model.uninstall(plugin)
        try await Stage.rest(2)
        XCTAssertNil(model.existingBrowser(for: plugin.id))
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: state.path)) ?? [], [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
        Stage.windows.first { $0 !== Stage.main }?.close()
    }

    /// A link, from the menu to the finished file.
    func testDownload() async throws {
        shell.overlayInFront(for: nil).present(NewTaskRequest(subject: .links(try site("file.bin").absoluteString)))
        try await confirm(in: shell.overlay, over: Stage.main, "newtask")
        try await Stage.until("the download") { self.model.store.tasks.first?.state == .completed }
        let task = try XCTUnwrap(model.store.tasks.first), file = try XCTUnwrap(task.openURL(in: model.layout))
        XCTAssertEqual(try Data(contentsOf: file).count, 300_000)
        XCTAssertEqual(file.deletingLastPathComponent().lastPathComponent, "Downloads")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o644)
        shell.picked = [task.id]
        try await Stage.rest(1)
        try await Stage.shoot(Stage.main, "main")
    }

    /// A link another app hands over while the last window is still on its way out, and one while a window is open.
    func testLinksOneAfterAnother() async throws {
        func hand(_ name: String) throws { model.handleOpenURL(try XCTUnwrap(URL(string: "indium://add?url=" + (try site("file.bin?" + name).absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")))) }
        try hand("first")
        try await Stage.until("the first window") { Stage.main?.attachedSheet != nil }
        try await Stage.rest()
        shell.overlay.newTaskClosed()
        try hand("second")
        try await Stage.rest(1)
        try hand("third")
        try await confirm(in: shell.overlay, over: Stage.main, "newtask-handed")
        try await Stage.until("its download") { self.model.store.tasks.map(\.state) == [.completed] }
        XCTAssertEqual(model.store.tasks.first?.entries.first?.request.url.query, "third")
    }

    /// A plug-in's window that closes answers for the form over it, and the form closes a moment later: that is one answer.
    func testTheFormGoesWithItsWindow() async throws {
        let request = NewTaskRequest(subject: .links(try site("file.bin?gone").absoluteString))
        let asked = Task { await model.askNewTask(request) }
        try await Stage.until("the form") { self.shell.overlay.newTask != nil && Stage.main?.attachedSheet != nil }
        shell.overlay.end()
        let made = await asked.value
        XCTAssertEqual(made, [])
        try await Stage.until("the form goes") { Stage.main?.attachedSheet == nil }
        try await Stage.rest()
        XCTAssertTrue(model.store.tasks.isEmpty)
    }

    func testBrowser() async throws {
        let plugin = try XCTUnwrap(model.plugins.plugins.first { $0.id.hasSuffix("/webdownload") })
        model.run(plugin)
        try await Stage.until("the plug-in's window") { self.shell.isShowing(plugin.id) && Stage.windows.contains { $0.title == plugin.manifest.name } }
        let window = Stage.windows.first { $0.title == plugin.manifest.name }, browser = try XCTUnwrap(model.browser(for: plugin))
        browser.open(try site("/"))
        let tab = try XCTUnwrap(browser.active)
        try await Stage.until("the page") { tab.title == "Indium test page" && !tab.isLoading }
        try await Stage.shoot(window, "browser")

        func click(_ selector: String) { tab.page?.run("document.querySelector(`\(selector)`).click()", in: .page, frame: nil) }
        // A file the page links to: asked over the plug-in's own window.
        click("a[href='file.bin']")
        let overlay = try XCTUnwrap(shell.running.first?.overlay)
        try await Stage.until("the question") { overlay.newTask != nil }
        XCTAssertNil(shell.overlay.newTask, "the main window has nothing to do with it")
        try await confirm(in: overlay, over: window, "browser-newtask")
        try await Stage.until("the file") { self.model.store.tasks.first?.state == .completed }
        XCTAssertNotNil(overlay.banner, "said where it was asked")
        // One only the page can make.
        click("#blob")
        try await Stage.until("the question for the page's own file") { overlay.newTask != nil }
        try await confirm(in: overlay, over: window, "browser-blob")
        try await Stage.until("the page's own file") { self.model.store.tasks.count == 2 && self.model.store.tasks.allSatisfy { $0.state == .completed } }
        // A question of the page's.
        click("#confirm")
        try await Stage.until("the page's question") { window?.attachedSheet != nil }
        try await Stage.rest()
        try Stage.answer(L("OK"), in: window?.attachedSheet)
        try await Stage.until("its answer") { window?.attachedSheet == nil }
        guard case .string(let said)? = try await tab.page?.evaluate("return document.getElementById('out').textContent", arg: .null, in: .page) else { return XCTFail("nothing said") }
        XCTAssertEqual(said, "confirm: true")
        // A window of the page's.
        click("#open")
        try await Stage.until("a tab for the page's window") { browser.tabs.count > 1 && browser.active?.title == "Second page" }
        try await Stage.rest()
        try await Stage.shoot(window, "browser-tabs")
        window?.close()
        try await Stage.until("the plug-in ends") { !self.shell.isShowing(plugin.id) }
        XCTAssertEqual(model.store.tasks.count, 2, "its tasks stay")
    }

    /// A download that ends is said when no window is to be seen, also with the app still in front.
    func testLookedAt() async throws {
        let window = try XCTUnwrap(Stage.main)
        try await Stage.toFront(window)
        XCTAssertTrue(Surroundings.isLookedAt)
        let open = Stage.windows
        open.forEach { $0.miniaturize(nil) }
        try await Stage.until("they are in the Dock") { open.allSatisfy(\.isMiniaturized) }
        XCTAssertFalse(Surroundings.isLookedAt)
        open.forEach { $0.deminiaturize(nil) }
        try await Stage.until("they are back") { Surroundings.isLookedAt }
    }

    /// What is written in the address is not the page's business, and what is written in the page not the address's.
    func testKeysAreForTheAddressOrThePage() async throws {
        let plugin = try XCTUnwrap(model.plugins.plugins.first { $0.id.hasSuffix("/webdownload") })
        model.run(plugin)
        try await Stage.until("the plug-in's window") { self.shell.isShowing(plugin.id) && Stage.windows.contains { $0.title == plugin.manifest.name } }
        let window = try XCTUnwrap(Stage.windows.first { $0.title == plugin.manifest.name }), browser = try XCTUnwrap(model.browser(for: plugin))
        browser.open(try site("/"))
        let tab = try XCTUnwrap(browser.active)
        try await Stage.until("the page") { tab.title == "Indium test page" && !tab.isLoading }
        // Neither the page nor the address takes a press while another program is in front.
        try await Stage.toFront(window)
        // One field all over the page.
        tab.page?.run("""
            window.heard = ''; document.body.innerHTML = '<textarea style="position:fixed;inset:0;width:100%;height:100%;font-size:40px"></textarea>';
            addEventListener('keydown', e => { window.heard += e.key }, true);
            """, in: .page, frame: nil)
        func heard() async throws -> String {
            guard case .string(let keys)? = try await tab.page?.evaluate("return window.heard + '|' + document.querySelector('textarea').value", arg: .null, in: .page) else { return "nothing" }
            return keys
        }
        func write(_ key: String, _ code: UInt16) async throws { Stage.key(key, code: code, in: window); try await Stage.rest() }
        func pressPage() async throws {
            Stage.click(CGPoint(x: window.frame.width / 2, y: window.frame.height / 3), in: window)
            try await Stage.until("the page has the keys") { !(window.firstResponder is NSText) && window.firstResponder !== window }
            try await Stage.rest()
        }
        try await Stage.rest()

        try await pressPage()
        try await write("p", 35)
        var keys = try await heard()
        XCTAssertEqual(keys, "p|p", "written in the page")

        try await Stage.click(try site("/").host()!, in: window)
        try await Stage.until("the address has the keys") { window.firstResponder is NSText }
        try await Stage.shoot(window, "browser-address")
        try await write("z", 6)
        keys = try await heard()
        XCTAssertEqual(keys, "p|p", "the page hears nothing of the address")
        XCTAssertEqual((window.firstResponder as? NSText)?.string.contains("z"), true, "written in the address")

        try await write("\u{1b}", 53)
        XCTAssertFalse(window.firstResponder is NSText, "Escape gives up")
        try await pressPage()
        try await write("q", 12)
        keys = try await heard()
        XCTAssertEqual(keys, "pq|pq", "written in the page again")

        try await Stage.click(try site("/").host()!, in: window)
        try await Stage.until("the address has the keys again") { window.firstResponder is NSText }
        (window.firstResponder as? NSTextView)?.insertText(try site("/second.html").absoluteString, replacementRange: NSRange(location: 0, length: (window.firstResponder as! NSText).string.utf16.count))
        try await write("\r", 36)
        try await Stage.until("the page that was written") { tab.title == "Second page" }
        window.close()
        try await Stage.until("the plug-in ends") { !self.shell.isShowing(plugin.id) }
    }
}
