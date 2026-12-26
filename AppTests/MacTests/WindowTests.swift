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
        let window = Stage.windows.first { $0.title == plugin.manifest.name }, browser = model.browser(for: plugin)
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
}
