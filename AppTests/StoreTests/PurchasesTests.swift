import DMCore
import StoreKit
import StoreKitTest
import XCTest
@testable import Indium

/// Runs the purchases against StoreKit/Indium.storekit (local StoreKit testing, no App Store Connect).
@MainActor
final class PurchasesTests: XCTestCase {
    private var session: SKTestSession!
    private var defaults: UserDefaults!
    private let suite = "PurchasesTests"

    override func setUp() async throws {
        AppModel.shared.purchases.stopListening()
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Indium", withExtension: "storekit"))
        session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    /// Buys what the window offers for the tier, or the item given.
    private func bought(_ purchases: Purchases, _ tier: UnlockTier, _ item: UnlockItem? = nil) async throws {
        if purchases.unlocks.loadState != .loaded { await purchases.unlocks.load() }
        let id = try XCTUnwrap((item ?? purchases.offer(tier))?.id)
        let product = try XCTUnwrap(purchases.unlocks.product(id))
        let message = await purchases.purchase(product)
        XCTAssertNil(message)
    }

    /// Waits for an update from the store. One in twenty does not come in tests, so then what the app does
    /// when it is in front again has to find it.
    private func wait(_ purchases: Purchases, _ done: () -> Bool) async throws {
        for _ in 0..<10 where !done() { try await Task.sleep(nanoseconds: 100_000_000) }
        if !done() { await purchases.catchUp() }
    }

    /// The test store loses what happens within milliseconds of a purchase: it reports no update then,
    /// or keeps a transaction that was finished.
    private func settle() async throws { try await Task.sleep(nanoseconds: 400_000_000) }

    /// The test store lists a transaction for a moment after it was finished.
    private func unfinished() async throws -> Int {
        var count = 0
        for _ in 0..<20 {
            count = 0
            for await _ in Transaction.unfinished { count += 1 }
            if count == 0 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return count
    }

    private func refund(_ id: String) async throws {
        try await settle()
        try session.refundTransaction(identifier: XCTUnwrap(session.allTransactions().first { $0.productIdentifier == id }).identifier)
    }

    private func offers(_ purchases: Purchases) -> [String?] {
        UnlockTier.allCases.map { purchases.offer($0).map { String($0.id.dropFirst("org.hujk.indium.unlock.".count)) } }
    }

    private func price(_ purchases: Purchases, _ tier: UnlockTier) -> Decimal? {
        purchases.offer(tier).flatMap { purchases.unlocks.product($0.id)?.price }
    }

    func testLoadsTheUnlocks() async {
        let purchases = Purchases(defaults: defaults)
        await purchases.unlocks.load()
        XCTAssertEqual(purchases.unlocks.loadState, .loaded)
        XCTAssertEqual(Set(purchases.unlocks.products.map(\.id)), Set(UnlockItem.all.map(\.id)))
        XCTAssertEqual(UnlockItem.all.map { $0.id.components(separatedBy: ".").last }, ["tier1", "tier2", "tier3", "tier1to2", "tier1to3", "tier2to3"])
        let tiers = UnlockItem.tiers.compactMap { purchases.unlocks.product($0.id) }
        XCTAssertEqual(tiers.map(\.displayName), ["\u{521D}\u{968E}", "\u{9032}\u{968E}", "\u{7121}\u{9650}"])
        XCTAssertEqual(tiers.map(\.description), ["\u{4E0B}\u{8F09}\u{6578}:5 \u{4EFB}\u{52D9}\u{6578}:10", "\u{4E0B}\u{8F09}\u{6578}:10 \u{4EFB}\u{52D9}\u{6578}:\u{4E0D}\u{9650}", "\u{4E0B}\u{8F09}\u{6578}:\u{4E0D}\u{9650} \u{4EFB}\u{52D9}\u{6578}:\u{4E0D}\u{9650}"])
        // Without a purchase the three cost their own price; with one, the difference.
        XCTAssertEqual(tiers.map { "\($0.price)" }, ["9.99", "19.99", "29.99"])
        XCTAssertTrue(purchases.unlocks.products.allSatisfy { $0.type == .nonConsumable })
        XCTAssertEqual(offers(purchases), ["tier1", "tier2", "tier3"])
        XCTAssertTrue(purchases.unlocks.products.allSatisfy { $0.type == .nonConsumable })
    }

    func testWhatEachTierUnlocks() async throws {
        let purchases = Purchases(defaults: defaults)
        XCTAssertEqual(purchases.allowance, Allowance(concurrent: 3, tasks: 3))
        var changes = 0
        purchases.onChange = { changes += 1 }
        try await bought(purchases, .first)
        XCTAssertEqual(purchases.allowance, Allowance(concurrent: 5, tasks: 10))
        try await bought(purchases, .second)
        XCTAssertEqual(purchases.allowance, Allowance(concurrent: 10, tasks: nil))
        try await bought(purchases, .third)
        XCTAssertEqual(purchases.allowance, .unlimited)
        XCTAssertEqual(changes, 3)
        XCTAssertEqual(purchases.bought.count, 3)
    }

    /// Unfinished purchases come back at every launch.
    func testWhatIsBoughtIsFinished() async throws {
        let purchases = Purchases(defaults: defaults)
        await purchases.unlocks.load()
        let product = try XCTUnwrap(purchases.unlocks.products.first)
        var left = 1
        // The test store loses some finishes that come right after the purchase, whoever sends them.
        for _ in 0..<3 where left > 0 {
            session.clearTransactions()
            try await settle()
            let message = await purchases.purchase(product)
            XCTAssertNil(message)
            XCTAssertNil(purchases.purchasing)
            left = try await unfinished()
        }
        XCTAssertEqual(left, 0)
    }

    func testAnUpgradeCostsTheDifference() async throws {
        let purchases = Purchases(defaults: defaults)
        try await bought(purchases, .first)
        XCTAssertEqual(offers(purchases), [nil, "tier1to2", "tier1to3"])
        XCTAssertEqual([.second, .third].map { price(purchases, $0).map { "\($0)" } }, ["9.99", "19.99"])
        try await bought(purchases, .second)
        XCTAssertEqual(purchases.owned, .second)
        XCTAssertEqual(offers(purchases), [nil, nil, "tier2to3"])
        XCTAssertEqual(price(purchases, .third).map { "\($0)" }, "9.99")
        try await bought(purchases, .third)
        XCTAssertEqual(purchases.owned, .third)
        XCTAssertEqual(offers(purchases), [nil, nil, nil])
    }

    func testStraightToTheTopFromTheFirst() async throws {
        let purchases = Purchases(defaults: defaults)
        try await bought(purchases, .first)
        try await bought(purchases, .third)
        XCTAssertEqual(purchases.bought, [UnlockItem.tiers[0].id, UnlockItem(from: .first, to: .third).id])
        XCTAssertEqual(purchases.owned, .third)
    }

    /// An upgrade is worth what it cost: refunding the cheap tier under it does not leave the high one.
    func testRefundingWhatWasUpgradedLeavesTheRest() async throws {
        let purchases = Purchases(defaults: defaults)
        try await bought(purchases, .first)
        try await bought(purchases, .second)
        try await refund(UnlockItem.tiers[0].id)
        try await wait(purchases) { purchases.owned == .first }
        XCTAssertEqual(purchases.owned, .first)
        // The usual upgrade is bought already: another of that price is offered.
        XCTAssertEqual(offers(purchases), [nil, "tier1", "tier1to3"])
        try await bought(purchases, .second)
        XCTAssertEqual(purchases.owned, .second)
    }

    func testTwoTiersBoughtApartAddUp() async throws {
        let purchases = Purchases(defaults: defaults)
        try await bought(purchases, .second)
        try await bought(purchases, .first, UnlockItem.tiers[0])
        XCTAssertEqual(purchases.owned, .third)
    }

    func testStaysUnlockedAfterARestart() async throws {
        try await bought(Purchases(defaults: defaults), .second)
        // Known before StoreKit has answered.
        let again = Purchases(defaults: defaults)
        XCTAssertEqual(again.owned, .second)
        await again.refresh()
        XCTAssertEqual(again.owned, .second)
        // A new installation remembers nothing, and StoreKit still knows.
        defaults.removePersistentDomain(forName: suite)
        let reinstalled = Purchases(defaults: defaults)
        await reinstalled.refresh()
        XCTAssertEqual(reinstalled.owned, .second)
    }

    func testARefundLeavesTheLowerTier() async throws {
        let purchases = Purchases(defaults: defaults)
        try await bought(purchases, .first)
        try await bought(purchases, .third)
        try await refund(UnlockItem(from: .first, to: .third).id)
        try await wait(purchases) { purchases.owned == .first }
        XCTAssertEqual(purchases.owned, .first)
        try await refund(UnlockItem.tiers[0].id)
        try await wait(purchases) { purchases.owned == nil }
        XCTAssertNil(purchases.owned)
        XCTAssertEqual(defaults.stringArray(forKey: Purchases.boughtKey), [])
    }

    func testAskToBuyUnlocksOnceApproved() async throws {
        session.askToBuyEnabled = true
        let purchases = Purchases(defaults: defaults)
        await purchases.unlocks.load()
        let message = await purchases.purchase(try XCTUnwrap(purchases.unlocks.product(UnlockItem.tiers[0].id)))
        XCTAssertEqual(message, "\u{7B49}\u{5F85}\u{6838}\u{51C6}\u{FF08}\u{4F8B}\u{5982}\u{5BB6}\u{9577}\u{540C}\u{610F}\u{FF09}\u{FF0C}\u{6838}\u{51C6}\u{5F8C}\u{6703}\u{81EA}\u{52D5}\u{5B8C}\u{6210}")
        XCTAssertNil(purchases.owned)
        try await settle()
        let pending = try XCTUnwrap(session.allTransactions().first)
        try session.approveAskToBuyTransaction(identifier: pending.identifier)
        try await wait(purchases) { purchases.owned != nil }
        XCTAssertEqual(purchases.owned, .first)
    }

    /// Without any update: coming back to the front is enough.
    func testCatchesUpWithoutUpdates() async throws {
        session.askToBuyEnabled = true
        let purchases = Purchases(defaults: defaults)
        purchases.stopListening()
        await purchases.unlocks.load()
        _ = await purchases.purchase(try XCTUnwrap(purchases.unlocks.product(UnlockItem.tiers[1].id)))
        try await settle()
        try session.approveAskToBuyTransaction(identifier: XCTUnwrap(session.allTransactions().first).identifier)
        try await settle()
        XCTAssertNil(purchases.owned)
        await purchases.catchUp()
        XCTAssertEqual(purchases.owned, .second)
        try await refund(UnlockItem.tiers[1].id)
        try await settle()
        XCTAssertEqual(purchases.owned, .second)
        await purchases.catchUp()
        XCTAssertNil(purchases.owned)
    }

    /// The app's own: what the user chose is kept, what is unlocked applies.
    func testTheQueueFollowsWhatIsUnlocked() async throws {
        let model = AppModel.shared, chosen = model.maxConcurrent
        defer { model.maxConcurrent = chosen }
        await model.purchases.refresh()
        model.maxConcurrent = 0
        XCTAssertEqual(model.concurrentDownloads, 3)
        XCTAssertEqual(model.coordinator.maxConcurrent, 3)
        try await bought(model.purchases, .first)
        XCTAssertEqual(model.coordinator.maxConcurrent, 5)
        try await bought(model.purchases, .third)
        XCTAssertEqual(model.coordinator.maxConcurrent, 0)
        session.clearTransactions()
        await model.purchases.refresh()
        XCTAssertEqual(model.coordinator.maxConcurrent, 3)
        XCTAssertEqual(model.maxConcurrent, 0)
    }

    func testWhatIsNeededIsMetByTheRightTiers() {
        func tiers(_ need: PurchaseNeed) -> [UnlockTier] { UnlockTier.allCases.filter { need.isMet(by: $0.allowance) } }
        XCTAssertEqual(tiers(.concurrent(5)), [.first, .second, .third])
        XCTAssertEqual(tiers(.concurrent(8)), [.second, .third])
        XCTAssertEqual(tiers(.concurrent(0)), [.third])
        XCTAssertEqual(tiers(.tasks(unfinished: 3, more: 1)), [.first, .second, .third])
        XCTAssertEqual(tiers(.tasks(unfinished: 3, more: 8)), [.second, .third])
        XCTAssertTrue(PurchaseNeed.tasks(unfinished: 2, more: 1).isMet(by: UnlockTier.free))
        XCTAssertFalse(PurchaseNeed.tasks(unfinished: 3, more: 1).isMet(by: UnlockTier.free))
        XCTAssertFalse(PurchaseNeed.tasks(unfinished: 1, more: 3).isMet(by: UnlockTier.free))
    }
}
