#if STORE_BUILD
import StoreKit
import SwiftUI

/// The "贊助開發" section of Settings (App Store build only). A tip unlocks nothing.
struct TipJarSection: View {
    @Environment(AppModel.self) private var model
    @State private var message: String?

    var body: some View {
        let jar = model.tipJar
        Section {
            switch jar.loadState {
            case .idle, .loading:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("載入中…").foregroundStyle(.secondary)
                }
            case .failed(let reason):
                VStack(alignment: .leading, spacing: 4) {
                    Text("無法載入贊助項目")
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                    Button("重試") { Task { await jar.load() } }
                }
            case .loaded:
                ForEach(jar.products, id: \.id) { product in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(product.displayName)
                            if !product.description.isEmpty {
                                Text(product.description).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if jar.purchasing == product.id {
                            ProgressView()
                        } else {
                            Button(product.displayPrice) {
                                Task { message = await jar.purchase(product) }
                            }
                            .buttonStyle(.bordered)
                            .disabled(jar.purchasing != nil)
                        }
                    }
                }
            }
            if jar.thanked {
                Label("謝謝你的贊助！", systemImage: "heart.fill").foregroundStyle(.pink)
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("贊助開發")
        } footer: {
            Text("贊助不會解鎖任何功能，所有功能都是免費的。每次都是單次付款，不會自動續訂。")
        }
        .task { if jar.loadState == .idle { await jar.load() } }
    }
}
#endif
