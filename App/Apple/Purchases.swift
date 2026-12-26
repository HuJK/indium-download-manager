#if STORE_BUILD
import DMCore
import Foundation
import Observation
import StoreKit

/// What the App Store build unlocks, once and for good (user decision 2026-12-24). The full build has no limits.
enum UnlockTier: Int, CaseIterable, Comparable {
    case first = 1, second, third

    /// Without a purchase.
    static let free = Allowance(concurrent: 3, tasks: 3)

    var allowance: Allowance {
        switch self {
        case .first: Allowance(concurrent: 5, tasks: 10)
        case .second: Allowance(concurrent: 10, tasks: nil)
        case .third: .unlimited
        }
    }

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// A product that unlocks: a tier, or the way from the one the user has to a higher one, at the difference in
/// price (user decision 2026-12-24; the App Store has one price for everybody, so upgrades are products of their own).
struct UnlockItem: Hashable {
    let from: UnlockTier?
    let to: UnlockTier

    static let tiers = UnlockTier.allCases.map { UnlockItem(from: nil, to: $0) }
    static let all = tiers + UnlockTier.allCases.flatMap { from in UnlockTier.allCases.filter { $0 > from }.map { UnlockItem(from: from, to: $0) } }

    /// What was paid for: the tiers are one, two and three steps.
    var steps: Int { to.rawValue - (from?.rawValue ?? 0) }
    var id: String { "org.hujk.indium.unlock.tier" + (from.map { "\($0.rawValue)to" } ?? "") + "\(to.rawValue)" }
}

/// Products of one kind, as the App Store describes them.
@MainActor
@Observable
final class ProductShelf {
    enum LoadState: Equatable {
        case idle, loading, loaded
        case failed(String)
    }

    let ids: [String]
    /// Cheapest first.
    private(set) var products: [Product] = []
    private(set) var loadState: LoadState = .idle

    init(_ ids: [String]) { self.ids = ids }

    func product(_ id: String) -> Product? { products.first { $0.id == id } }

    func load() async {
        guard loadState != .loading else { return }
        loadState = .loading
        do {
            products = try await Product.products(for: ids).sorted { $0.price < $1.price }
            loadState = products.isEmpty ? .failed(L("The App Store doesn't have these items right now")) : .loaded
        } catch {
            loadState = .failed(error.localizedDescription)
        }
    }
}

/// App Store build only: the unlocks, sold through In-App Purchase. Non-consumables, created in App Store Connect
/// with exactly these IDs; `StoreKit/Indium.storekit` mirrors them for testing in Xcode and in `IndiumStoreTests`.
@MainActor
@Observable
final class Purchases {
    static let boughtKey = "unlocks"

    let unlocks = ProductShelf(UnlockItem.all.map(\.id))

    /// The unlocks the user bought (product ids). What it was last time counts until StoreKit has answered,
    /// which it also does without a network.
    private(set) var bought: Set<String> {
        didSet {
            guard bought != oldValue else { return }
            defaults.set(bought.sorted(), forKey: Self.boughtKey)
            onChange?()
        }
    }
    /// The steps bought, added up: whoever gets the first tier refunded after an upgrade keeps what the upgrade cost.
    var owned: UnlockTier? {
        UnlockTier(rawValue: min(UnlockItem.all.filter { bought.contains($0.id) }.reduce(0) { $0 + $1.steps }, UnlockTier.allCases.count))
    }
    var allowance: Allowance { owned?.allowance ?? UnlockTier.free }
    /// Called when `allowance` changed.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?

    /// The product being bought, while the purchase sheet is up.
    private(set) var purchasing: String?
    private(set) var restoring = false
    @ObservationIgnored private var updates: Task<Void, Never>?
    /// Transactions reported as refunded: StoreKit's list of what the user owns still has them for a moment.
    @ObservationIgnored private var revoked = Set<UInt64>()
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        bought = Set(defaults.stringArray(forKey: Self.boughtKey) ?? [])
        // What completes outside `purchase(_:)` (Ask to Buy, a purchase interrupted by the app quitting, one
        // on another device, a refund) arrives here and must be finished too, or StoreKit keeps delivering it.
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                await self?.handle(result)
            }
        }
        Task { await refresh() }
    }

    deinit { updates?.cancel() }

    /// The app is in front again: takes what was approved, bought elsewhere or refunded meanwhile, in case
    /// StoreKit's update did not come. Without this the user would have to start the app again.
    func catchUp() async {
        for await result in Transaction.unfinished { await handle(result) }
        await refresh()
    }

    /// For the tests, which make their own.
    func stopListening() { updates?.cancel() }

    /// What to buy to get to this tier: the tier itself, or the upgrade from the one the user has. Nil: they have it.
    /// After a refund that one may be bought already; another of the same size does it then.
    func offer(_ tier: UnlockTier) -> UnlockItem? {
        let fitting = UnlockItem.all.filter { $0.steps == tier.rawValue - (owned?.rawValue ?? 0) && !bought.contains($0.id) }
        return fitting.first { $0.from == owned && $0.to == tier } ?? fitting.first
    }

    /// Asks StoreKit what the user owns. What is bought while it answers is kept.
    func refresh() async {
        let before = bought
        var found = Set<String>()
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result, !revoked.contains(transaction.id),
                  unlocks.ids.contains(transaction.productID) else { continue }
            found.insert(transaction.productID)
        }
        bought = found.union(bought.subtracting(before))
    }

    /// Buys one. Returns a line to show the user, or nil when there is nothing to say (done, or the user cancelled).
    func purchase(_ product: Product) async -> String? {
        purchasing = product.id
        defer { purchasing = nil }
        do {
            switch try await product.purchase() {
            case .success(let result):
                return await handle(result) ? nil : L("This transaction couldn't be verified")
            case .pending:
                return L("Waiting for approval (for example a parent's). It finishes by itself once approved")
            case .userCancelled:
                return nil
            @unknown default:
                return nil
            }
        } catch {
            return error.localizedDescription
        }
    }

    /// "Restore Purchases": asks the App Store again, which may ask the user to sign in. Returns a line like `purchase`.
    func restore() async -> String? {
        restoring = true
        defer { restoring = false }
        do {
            try await AppStore.sync()
        } catch StoreKitError.userCancelled {
            return nil
        } catch {
            return error.localizedDescription
        }
        await refresh()
        return bought.isEmpty ? L("Nothing has been purchased with this Apple Account") : L("Restored")
    }

    /// Gives what was bought, then finishes the transaction. Returns whether it was verified.
    @discardableResult
    private func handle(_ result: VerificationResult<Transaction>) async -> Bool {
        guard case .verified(let transaction) = result else {
            await result.unsafePayloadValue.finish()
            return false
        }
        if unlocks.ids.contains(transaction.productID) {
            // Refunded or taken back: what is left may still be a lower tier.
            if transaction.revocationDate == nil {
                bought.insert(transaction.productID)
            } else {
                revoked.insert(transaction.id)
                await refresh()
            }
        }
        await transaction.finish()
        return true
    }
}
#endif
