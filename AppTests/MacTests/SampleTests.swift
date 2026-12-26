import DMCore
import DMLinux
import XCTest
@testable import Indium

/// In both editions.
@MainActor
final class SampleTests: XCTestCase {
    private var model: AppModel { .shared }

    /// A plug-in that is a WASM program, in the app with its own signature.
    func testProgram() async throws {
        try Stage.requireOwnHome()
        XCTAssertEqual(LinuxBackend.translates, BuildFlavor.current == .full, "Indium SE makes no code while it runs")
        try await Stage.until("the main window") { Stage.main != nil }
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "indium-plugin-unpack", withExtension: nil))
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("unpack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        for name in ["plugin.json", "unpack.wasm", "locales"] { try FileManager.default.copyItem(at: sample.appendingPathComponent(name), to: copy.appendingPathComponent(name)) }
        let plugin = try model.plugins.install(from: copy, namespace: OfficialSource.unsigned.id)
        defer { model.uninstall(plugin) }
        try await Stage.until("its engine") { self.model.coordinator.registeredEngineIDs.contains(plugin.id) }
        let site = try XCTUnwrap(ProcessInfo.processInfo.environment["INDIUM_SITE"])
        let form = NewTaskForm(NewTaskRequest(subject: .links(site + "pack.zip")), model: model)
        form.begin()
        // The Downloads folder is the user's.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Unpacked \(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        form.spot = try SaveSpot(folder, in: model.layout)
        try await Stage.until("what it is") { form.canMake && form.lead?.id == plugin.id }
        let isMade = await form.make { true }
        XCTAssertTrue(isMade)
        try await Stage.until("the files", 30) { self.model.store.tasks.first?.state == .completed || self.model.store.tasks.first?.state == .failed }
        let task = try XCTUnwrap(model.store.tasks.first)
        XCTAssertEqual(task.state, .completed, task.trouble ?? "")
        let names = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".txt") }
        XCTAssertEqual(names.map { ($0 as NSString).lastPathComponent }.sorted(), ["one.txt", "two.txt"])
        model.delete(task.id, deleteFiles: true)
    }
}
