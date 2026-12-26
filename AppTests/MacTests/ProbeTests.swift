import DMCore
import SwiftUI
import XCTest
@testable import Indium

/// Rows of the shared pages that go while they are on screen: SwiftUI's tables on a Mac draw them once more.
@MainActor
final class ProbeTests: XCTestCase {
    private func show(_ view: some View, _ change: () async throws -> Void) async throws {
        try Stage.requireOwnHome()
        let window = AppWindow("probe", size: CGSize(width: 700, height: 500), content: view.surrounded(.shared, Stage.shell, Stage.shell.overlay, AppDelegate.windows))
        window.show(); try await Stage.rest(0.4); try await change(); try await Stage.rest(0.6); window.close(); try await Stage.rest(0.2)
    }
    func testSources() async throws {
        let markets = AppModel.shared.markets, source = try XCTUnwrap(markets.sources.last)
        try await show(NavigationStack { SourcesView() }) { markets.remove(source) }
        XCTAssertFalse(markets.sources.contains { $0.id == source.id })
    }
    func testPlugins() async throws {
        let model = AppModel.shared, plugin = try XCTUnwrap(model.plugins.plugins.first { $0.id.hasSuffix("/web-media") })
        try await show(NavigationStack { PluginManagerView() }) { model.uninstall(plugin) }
        XCTAssertNil(model.plugins.plugin(plugin.id))
    }
}
