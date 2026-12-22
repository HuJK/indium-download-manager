#if STORE_BUILD
import Foundation
import Observation
import StoreKit

/// App Store build only: tips through In-App Purchase (user decision 2026-12-20: purely a donation,
/// every feature stays free). The products are consumables created in App Store Connect with exactly
/// these IDs; `StoreKit/Indium.storekit` mirrors them for testing in Xcode and in `IndiumStoreTests`.
@MainActor
@Observable
final class TipJar {
    static let productIDs = ["org.hujk.indium.tip.small", "org.hujk.indium.tip.medium", "org.hujk.indium.tip.large"]

    enum LoadState: Equatable {
        case idle, loading, loaded
        case failed(String)
    }

    private(set) var products: [Product] = []
    private(set) var loadState: LoadState = .idle
    /// The product being bought, while the purchase sheet is up.
    private(set) var purchasing: String?
    /// A tip went through during this launch: show the thank-you line.
    private(set) var thanked = false
    @ObservationIgnored private var updates: Task<Void, Never>?

    init() {
        // Tips that complete outside `purchase(_:)` (Ask to Buy, a purchase interrupted by the app
        // quitting) arrive here and must be finished too, or StoreKit keeps delivering them.
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                await self?.handle(result)
            }
        }
    }

    func load() async {
        guard loadState != .loading else { return }
        loadState = .loading
        do {
            products = try await Product.products(for: Self.productIDs).sorted { $0.price < $1.price }
            loadState = products.isEmpty ? .failed("目前沒有可用的贊助項目") : .loaded
        } catch {
            loadState = .failed(error.localizedDescription)
        }
    }

    /// Buys one tip. Returns a line to show the user, or nil when there is nothing to say
    /// (done, or the user cancelled).
    func purchase(_ product: Product) async -> String? {
        purchasing = product.id
        defer { purchasing = nil }
        do {
            switch try await product.purchase() {
            case .success(let result):
                return await handle(result) ? nil : "這筆交易沒有通過驗證"
            case .pending:
                return "等待核准（例如家長同意），核准後會自動完成"
            case .userCancelled:
                return nil
            @unknown default:
                return nil
            }
        } catch {
            return error.localizedDescription
        }
    }

    /// Finishes the transaction (a tip delivers nothing, so there is nothing to do first).
    /// Returns whether it was verified.
    @discardableResult
    private func handle(_ result: VerificationResult<Transaction>) async -> Bool {
        switch result {
        case .verified(let transaction):
            await transaction.finish()
            if Self.productIDs.contains(transaction.productID), transaction.revocationDate == nil { thanked = true }
            return true
        case .unverified(let transaction, _):
            await transaction.finish()
            return false
        }
    }
}
#endif
