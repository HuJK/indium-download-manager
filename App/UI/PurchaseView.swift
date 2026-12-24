#if STORE_BUILD
import DMCore
import StoreKit
import SwiftUI

/// What the user wanted that is not unlocked yet: the reason the purchase window opened.
enum PurchaseNeed: Identifiable, Hashable {
    /// Making `more` tasks while this many are not downloaded yet.
    case tasks(unfinished: Int, more: Int)
    /// Settings > Simultaneous Downloads; 0: no limit.
    case concurrent(Int)

    var id: Self { self }

    func isMet(by allowance: Allowance) -> Bool {
        switch self {
        case .tasks(let unfinished, let more): allowance.allows(tasks: unfinished + more)
        case .concurrent(let count): allowance.allows(concurrent: count)
        }
    }

    func explanation(_ now: Allowance) -> String {
        switch self {
        case .tasks(let unfinished, let more):
            more > 1 ? L("Tasks not finished downloading: \(unfinished), and this would add \(more). The limit now is \(Self.amount(now.tasks)); finished ones don't count.")
                : L("Tasks not finished downloading: \(unfinished). The limit now is \(Self.amount(now.tasks)); finished ones don't count.")
        case .concurrent(let count):
            L("\"Simultaneous Downloads: \(Self.amount(count == 0 ? nil : count))\" has to be unlocked first. The limit now is \(Self.amount(now.concurrent)).")
        }
    }

    static func amount(_ limit: Int?) -> String { limit.map(String.init) ?? L("Unlimited") }
}

/// The purchase window (App Store build): the three unlocks. It closes by itself once what the user wanted
/// is unlocked, and tells the one who opened it; closed without that, nothing changed.
struct PurchaseView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let need: PurchaseNeed
    var onUnlocked: @MainActor () -> Void = {}
    @State private var message: String?

    var body: some View {
        let purchases = model.purchases
        NavigationStack {
            List {
                Section { Text(need.explanation(purchases.allowance)) }
                Section {
                    switch purchases.unlocks.loadState {
                    case .idle, .loading:
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Loading...").foregroundStyle(.secondary)
                        }
                    case .failed(let reason):
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Couldn't load the items")
                            Text(reason).font(.caption).foregroundStyle(.secondary)
                            Button("Try Again") { Task { await purchases.unlocks.load() } }
                        }
                    case .loaded:
                        ForEach(UnlockTier.allCases, id: \.self) { row($0) }
                    }
                    if let message { Text(message).font(.callout).foregroundStyle(.secondary) }
                } footer: {
                    Text("Pay once, unlocked forever")
                }
                Section {
                    Button("Restore Purchases") { Task { message = await purchases.restore() } }
                        .disabled(purchases.restoring || purchases.purchasing != nil)
                }
            }
            .windowTitle("Unlock More Downloads")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .interactiveDismissDisabled(purchases.purchasing != nil)
        .task { if purchases.unlocks.loadState != .loaded { await purchases.unlocks.load() } }
        .onChange(of: purchases.allowance) { _, now in
            guard need.isMet(by: now) else { return }
            onUnlocked()
            dismiss()
        }
    }

    /// A tier by its name, with the price of what gets the user there from what they have.
    private func row(_ tier: UnlockTier) -> some View {
        let purchases = model.purchases, has = purchases.owned.map { tier <= $0 } ?? false
        let product = purchases.offer(tier).flatMap { purchases.unlocks.product($0.id) }
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(purchases.unlocks.product(UnlockItem(from: nil, to: tier).id)?.displayName ?? Self.text(tier.allowance))
                Text(Self.text(tier.allowance)).font(.caption).foregroundStyle(.secondary)
                if !has, !need.isMet(by: tier.allowance) {
                    Text("Not enough for this").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            if has {
                Text("\(Image(systemName: "checkmark")) \(tier == purchases.owned ? L("Purchased") : L("Included"))").font(.callout).foregroundStyle(.secondary)
            } else if let product, purchases.purchasing == product.id {
                ProgressView()
            } else if let product {
                Button(product.displayPrice) { Task { message = await purchases.purchase(product) } }
                    .buttonStyle(.bordered)
                    .disabled(purchases.purchasing != nil || purchases.restoring)
            } else {
                Text("Not available now").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    /// In the user's words (2026-12-24); the products' descriptions in the App Store say the same.
    private static func text(_ allowance: Allowance) -> String {
        L("Downloads: \(PurchaseNeed.amount(allowance.concurrent)) - Tasks: \(PurchaseNeed.amount(allowance.tasks))")
    }
}
#endif
