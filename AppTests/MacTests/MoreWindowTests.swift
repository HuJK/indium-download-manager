import AVKit
import DMCore
import Quartz
import WebKit
import XCTest
@testable import Indium

/// The windows a user sees now and then: the player, Quick Look, a sign-in.
@MainActor
final class MoreWindowTests: XCTestCase {
    private var model: AppModel { .shared }
    private var site: String { get throws { try XCTUnwrap(ProcessInfo.processInfo.environment["INDIUM_SITE"]) } }

    override func setUp() async throws {
        continueAfterFailure = false
        try Stage.requireOwnHome()
        try await Stage.until("the main window") { Stage.main != nil }
        for task in model.store.tasks { model.delete(task.id, deleteFiles: true) }
    }

    func testPlayer() async throws {
        let form = NewTaskForm(NewTaskRequest(subject: .links(try site + "film.mp4")), model: model)
        form.begin()
        try await Stage.until("what it is") { form.canMake }
        let isMade = await form.make { true }
        XCTAssertTrue(isMade)
        try await Stage.until("the film", 20) { self.model.store.tasks.first?.state == .completed }
        let task = try XCTUnwrap(model.store.tasks.first)
        Stage.shell.page = .downloads(.all)
        Stage.shell.picked = [task.id]

        // Space in the list, and again.
        Stage.main?.makeKeyAndOrderFront(nil)
        try await Stage.rest()
        XCTAssertTrue(Stage.focusList())
        Stage.key(" ", code: 49, in: Stage.main)
        try await Stage.until("Quick Look") { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }
        try await Stage.rest()
        Stage.shell.quickLook = nil
        try await Stage.until("it is gone") { !QLPreviewPanel.shared().isVisible }

        // Two clicks on a file open it in the user's own app, so: the button in the task's information.
        let item = try XCTUnwrap(TaskFiles(task).items().first)
        model.player.play(item, of: task.id)
        func view() -> AVPlayerView? { Stage.windows.lazy.compactMap { $0.contentView as? AVPlayerView }.first }
        try await Stage.until("the player") { (view()?.player?.currentTime().seconds ?? 0) > 1 }
        view()?.player?.isMuted = true
        try await Stage.shoot(view()?.window, "player")
        XCTAssertEqual(view()?.window?.title, "film")
        view()?.window?.close()
        try await Stage.rest()
        XCTAssertNil(view())
    }

    func testSignIn() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("members-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{ "id": "members", "name": "Members", "version": "1", "type": "task", "operation": { "env": "js", "entry": "o.js", "permissions": { "network": ["127.0.0.1.nip.io"] } }, "accounts": [{ "id": "site", "type": "web", "start": "\#(try site)login.html", "doneWhenCookie": "sid" }] }"#.utf8)
            .write(to: folder.appendingPathComponent("plugin.json"))
        try Data("indium.http = null;".utf8).write(to: folder.appendingPathComponent("o.js"))
        let plugin = try model.plugins.install(from: folder, namespace: OfficialSource.unsigned.id)
        defer { model.uninstall(plugin) }
        let before = Set(Stage.windows)
        var isIn = false
        AppDelegate.windows.signIn(try XCTUnwrap(model.loginRequest(plugin, account: nil) { isIn = true }))
        try await Stage.until("its window") { Stage.windows.contains { !before.contains($0) } }
        let window = try XCTUnwrap(Stage.windows.first { !before.contains($0) })
        // It cannot be seen before it is on the screen.
        try await Stage.rest(1)
        try await Stage.shoot(window, "sign-in")
        XCTAssertGreaterThan(window.contentLayoutRect.height, 500)
        // A page hears no clicks while something else is in front.
        func page(_ view: NSView?) -> WKWebView? { (view as? WKWebView) ?? view?.subviews.lazy.compactMap(page).first }
        _ = try await XCTUnwrap(page(window.contentView)).evaluateJavaScript("document.querySelector('button').click()")
        try await Stage.until("signed in") { isIn }
        try await Stage.until("its window is gone") { !window.isVisible }
    }

    /// A plug-in's program asks with a form, then with a page: each in a window that is large enough for it.
    func testQuestions() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("asker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{ "id": "asker", "name": "Asker", "version": "1", "type": "task", "engine": { "env": "js", "entry": "e.js", "permissions": { "network": ["127.0.0.1.nip.io"], "web": { "navigate": ["127.0.0.1.nip.io"] } } } }"#.utf8)
            .write(to: folder.appendingPathComponent("plugin.json"))
        try Data("""
        indium.engine.onStart(async (start) => {
          const form = await indium.prompt.form({ title: 'Archive password', message: 'This file has a password', fields: [{ name: 'word', title: 'Password', type: 'string', value: 'abc' }] });
          const seen = await indium.prompt.web({ url: '\(try site)second.html', title: 'Check' }, async (page) => {
            // Long enough to be looked at.
            await new Promise((next) => setTimeout(next, 2500));
            for (;;) {
              const title = await page.evaluate(() => document.title);
              if (title === 'Second page') return title;
              await new Promise((next) => setTimeout(next, 200));
            }
          });
          indium.progress({ phase: 'said ' + form.word + ', seen ' + seen });
        });
        """.utf8).write(to: folder.appendingPathComponent("e.js"))
        let plugin = try model.plugins.install(from: folder, namespace: OfficialSource.unsigned.id)
        defer { model.uninstall(plugin) }
        try await Stage.until("its engine") { self.model.coordinator.registeredEngineIDs.contains(plugin.id) }
        let form = NewTaskForm(NewTaskRequest(subject: .links(try site + "file.bin")), model: model)
        form.begin()
        form.pick(plugin.id)
        try await Stage.until("what it is") { form.canMake }
        let before = Set(Stage.windows)
        let isMade = await form.make { true }
        XCTAssertTrue(isMade)
        func asking() -> NSWindow? { Stage.windows.first { !before.contains($0) && $0.isVisible } }
        try await Stage.until("the form") { asking() != nil }
        try await Stage.rest(1)
        let first = try XCTUnwrap(asking())
        try await Stage.shoot(first, "question-form")
        XCTAssertGreaterThan(first.contentLayoutRect.height, 250)
        try await Stage.click(L("Send"), in: first)
        try await Stage.until("the page") { asking().map { $0 !== first } == true }
        try await Stage.rest(0.5)
        try await Stage.shoot(asking(), "question-page")
        XCTAssertGreaterThan(asking()?.contentLayoutRect.height ?? 0, 250)
        try await Stage.until("both answers") { self.model.store.tasks.first.flatMap { self.model.store.liveProgress[$0.id]?.phase } == "said abc, seen Second page" }
        XCTAssertNil(asking(), "the page goes with its answer")
    }
}
