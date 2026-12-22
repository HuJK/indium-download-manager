import StoreKit
import StoreKitTest
import XCTest
@testable import Indium

/// Runs the tip jar against StoreKit/Indium.storekit (local StoreKit testing, no App Store Connect).
@MainActor
final class TipJarTests: XCTestCase {
    private var session: SKTestSession!

    override func setUp() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Indium", withExtension: "storekit"))
        session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
    }

    func testLoadsTheTipsInPriceOrder() async {
        let jar = TipJar()
        await jar.load()
        XCTAssertEqual(jar.loadState, .loaded)
        XCTAssertEqual(jar.products.map(\.id), TipJar.productIDs)
        XCTAssertTrue(jar.products.allSatisfy { $0.type == .consumable })
    }

    func testATipIsFinishedAndThanked() async throws {
        let jar = TipJar()
        await jar.load()
        let product = try XCTUnwrap(jar.products.first)
        let message = await jar.purchase(product)
        XCTAssertNil(message)
        XCTAssertTrue(jar.thanked)
        XCTAssertNil(jar.purchasing)
        var unfinished = 0
        for await _ in Transaction.unfinished { unfinished += 1 }
        XCTAssertEqual(unfinished, 0, "consumable tips must be finished")
        // Consumables can be bought again.
        let again = await jar.purchase(product)
        XCTAssertNil(again)
        XCTAssertEqual(session.allTransactions().count, 2)
    }

    func testAskToBuyIsPendingThenFinishedFromUpdates() async throws {
        session.askToBuyEnabled = true
        let jar = TipJar()
        await jar.load()
        let product = try XCTUnwrap(jar.products.last)
        let message = await jar.purchase(product)
        XCTAssertEqual(message, "等待核准（例如家長同意），核准後會自動完成")
        XCTAssertFalse(jar.thanked)
        let pending = try XCTUnwrap(session.allTransactions().first)
        try session.approveAskToBuyTransaction(identifier: pending.identifier)
        for _ in 0..<50 where !jar.thanked { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(jar.thanked, "the approved tip arrives through Transaction.updates")
    }
}
