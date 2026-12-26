import DMCore
import XCTest
@testable import Indium

@MainActor
final class SandboxTests: XCTestCase {
    private var model: AppModel { .shared }

    override func setUp() async throws {
        continueAfterFailure = false
        try XCTSkipUnless(model.layout.supportRoot.path.contains("/Containers/"), "not in a sandbox")
        try await Stage.until("the main window") { Stage.main != nil }
        for task in model.store.tasks { model.delete(task.id, deleteFiles: true) }
    }

    func testWindows() async throws {
        XCTAssertFalse(BuildFlavor.hasBitTorrent)
        XCTAssertNotNil(model.purchases)
        try await Stage.until("the local proxy") { self.model.webProxy.isRunning }
        for page in [MainPage.downloads(.all), .plugins] { Stage.shell.page = page; try await Stage.rest(0.4) }
        AppDelegate.windows.showSettings()
        try await Stage.rest(0.6)
        Stage.windows.filter { $0 !== Stage.main }.forEach { $0.close() }
        XCTAssertTrue(FileManager.default.isWritableFile(atPath: model.layout.downloadsRoot.path), "the user's Downloads folder")
    }

    /// Saved in a folder of the test's own: the Downloads folder is the user's.
    func testDownload() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Picked \(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let spot = try SaveSpot(folder, in: model.layout)
        let site = try XCTUnwrap(ProcessInfo.processInfo.environment["INDIUM_SITE"])
        let form = NewTaskForm(NewTaskRequest(subject: .links(site + "file.bin")), model: model)
        form.begin()
        form.spot = spot
        try await Stage.until("what it is") { form.canMake }
        let isMade = await form.make { true }
        XCTAssertTrue(isMade)
        try await Stage.until("the file", 20) { self.model.store.tasks.first?.state == .completed }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }, ["file.bin"])
        // Its bookmark is found again, as after the next start.
        let again = SavePlaces(file: model.layout.supportRoot.appendingPathComponent("places.json"))
        let place = try XCTUnwrap(spot.outside)
        XCTAssertNotNil(again.url(place))
        model.layout.places.remove(place)
    }

    func testBrowser() async throws {
        let plugin = try XCTUnwrap(model.plugins.plugins.first { $0.id.hasSuffix("/webdownload") })
        model.run(plugin)
        let browser = model.browser(for: plugin), site = try XCTUnwrap(ProcessInfo.processInfo.environment["INDIUM_SITE"])
        browser.open(URL(string: site)!)
        let tab = try XCTUnwrap(browser.active)
        try await Stage.until("the page") { tab.title == "Indium test page" }
        Stage.shell.close(plugin.id)
    }
}
