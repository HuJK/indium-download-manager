import SwiftUI
import UniformTypeIdentifiers
import DMCore
import DMMarket

/// 新增插件 (+ on the plugins tab): one plain list of what can be installed, whatever update source it is
/// from (user decision 2026-12-22: it should not feel like a store). Indexes are signature-checked;
/// bundles are hash-checked.
struct AddPluginView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    #if !STORE_BUILD
    @State private var importing = false
    @State private var importError: String?
    #endif

    private var offers: [MarketService.Offer] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return model.markets.offers }
        return model.markets.offers.filter { offer in
            [offer.entry.name, offer.entry.summary, offer.entry.author, offer.entry.id].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let focus = model.markets.focus(model.marketFocus) {
                    Section("網頁上的安裝連結") { MarketFocusView(focus: focus) }
                }
                Section {
                    ForEach(offers) { OfferRow(offer: $0) }
                    if offers.isEmpty, !model.markets.loading {
                        Text(search.isEmpty ? nothing : "沒有符合的插件").foregroundStyle(.secondary)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.markets.failures, id: \.name) { failure in
                            Text(BuildFlavor.current.canManageSources ? "「\(failure.name)」：\(failure.text)" : failure.text)
                        }
                    }
                }
                #if !STORE_BUILD
                if model.markets.allowsUnsigned {
                    Section {
                        Button { importing = true } label: {
                            Label("從資料夾或 .user.js 安裝插件", systemImage: "folder.badge.plus")
                        }
                        if let importError { Text(importError).font(.callout).foregroundStyle(.red) }
                    } footer: {
                        Text("自己的插件資料夾、只有 manifest.json 的 Gopeed 擴充，或一個使用者腳本（.user.js）。這些插件沒有人審核過。")
                    }
                }
                #endif
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜尋")
            .navigationTitle("新增插件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            #if !STORE_BUILD
            .fileImporter(isPresented: $importing, allowedContentTypes: [.folder, .javaScript]) { installLocal($0) }
            #endif
            .refreshable { await model.markets.refresh() }
            // Every time the screen opens, so revocations reach the app (user decision 2026-12-20).
            .task { await model.markets.refresh() }
            .banner(offset: 20)
            .overlay {
                if model.markets.loading, model.markets.offers.isEmpty { ProgressView() }
            }
        }
    }

    private var nothing: String {
        guard BuildFlavor.current.canManageSources else { return "現在沒有可以新增的插件" }
        let hasSigned = model.markets.sources.contains { $0.isEnabled && !$0.isUnsigned }
        return hasSigned ? "現在沒有可以新增的插件" : "沒有開著的更新源。到「設定 → 更新源」新增或打開"
    }
}

#if !STORE_BUILD
extension AddPluginView {
    /// Full build only: install an unreviewed plugin folder (ours, or a bare Gopeed extension), or a
    /// single userscript (`.user.js`, plan section 14).
    private func installLocal(_ result: Result<URL, Error>) {
        do {
            var folder = try result.get()
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            if !folder.hasDirectoryPath {
                guard folder.lastPathComponent.lowercased().hasSuffix(".user.js") else {
                    importError = "只能匯入插件資料夾或 .user.js 檔案"
                    return
                }
                // A userscript: its @require / @resource are fetched once, then the user decides (install window).
                let data = try Data(contentsOf: folder)
                guard data.count <= UserscriptSideload.maxScriptBytes, let source = String(data: data, encoding: .utf8) else {
                    importError = "看不懂這個 .user.js（要是 UTF-8，最多 \(UserscriptSideload.maxScriptBytes >> 20) MB）"
                    return
                }
                let name = folder.lastPathComponent
                dismiss()
                // After this window has gone, so the install window can open where it was.
                Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    model.userscriptInstaller.offer(source: source, fileName: name)
                }
                return
            }
            let plugin = try model.plugins.install(from: folder, namespace: "local")
            dismiss()
            model.showBanner("已安裝（未經審核）：\(plugin.manifest.name)")
        } catch {
            importError = "安裝失敗：\(error.localizedDescription)"
        }
    }
}
#endif

/// A plugin that can be installed.
struct OfferRow: View {
    @Environment(AppModel.self) private var model
    let offer: MarketService.Offer

    var body: some View {
        let entry = offer.entry
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "puzzlepiece.extension")
                .font(.title2).foregroundStyle(.blue)
                .frame(width: 40, height: 40)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name).font(.body.weight(.medium))
                Text(entry.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if let chip = entry.releaseChip { Chip(text: chip, color: entry.release.matchesSource ? .green : .orange) }
                // Someone else's source: said, but small.
                if let source = model.markets.sources.first(where: { $0.id == offer.source.id }), !model.markets.isPreset(source) {
                    Text("來自 \(source.name)").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            OfferButton(offer: offer)
        }
        .padding(.vertical, 2)
    }
}

/// 安裝 or 更新. Downloads and checks the plugin, then asks (`MarketInstallView`) unless an update wants
/// nothing new.
struct OfferButton: View {
    @Environment(AppModel.self) private var model
    let offer: MarketService.Offer
    @State private var working = false
    /// A downloaded plugin whose permissions the user is looking at.
    @State private var prepared: MarketService.Prepared?
    /// The same, until its window is closed: only then its files go (SwiftUI may build the window twice).
    @State private var waiting: MarketService.Prepared?
    @State private var failure: String?

    var body: some View {
        // A container that stays while its content changes, or the window would open anew.
        ZStack { content }
            .sheet(item: $prepared, onDismiss: {
                if let waiting { model.markets.discard(waiting) }
                waiting = nil
            }) { MarketInstallView(prepared: $0) }
            .alert("沒有安裝", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("好") {}
            } message: {
                Text(failure ?? "")
            }
    }

    @ViewBuilder
    private var content: some View {
        let entry = offer.entry, installed = model.markets.installed(entry, from: offer.source)
        if !entry.isInstallable {
            Text(entry.isDelisted ? "已下架" : "已撤銷").font(.caption).foregroundStyle(.red)
        } else if !model.markets.isSupported(entry) {
            Text("此版本不支援").font(.caption).foregroundStyle(.secondary)
        } else if working {
            ProgressView()
        } else if let installed, MarketEntry.compareVersions(entry.version, installed.manifest.version) != .orderedDescending {
            Text("已安裝").font(.caption).foregroundStyle(.secondary)
        } else {
            Button(installed == nil ? "安裝" : "更新", action: install).buttonStyle(.bordered)
        }
    }

    private func install() {
        working = true
        Task {
            do {
                let ready = try await model.markets.prepare(offer.entry, from: offer.source)
                if ready.needsAnswer {
                    waiting = ready
                    prepared = ready
                } else {
                    try model.markets.finish(ready)
                    model.showBanner("已更新：\(offer.entry.name) \(offer.entry.version)")
                }
            } catch {
                // An alert: why an update is refused (another author) is worth reading.
                failure = error.marketText
            }
            working = false
        }
    }
}

/// What a directory page's install link points at: the plugin with its permissions, or why it can't
/// be installed. Nothing is installed until the user taps 安裝.
private struct MarketFocusView: View {
    @Environment(AppModel.self) private var model
    let focus: MarketService.Focus

    var body: some View {
        switch focus {
        case .unknownMarket(let list):
            VStack(alignment: .leading, spacing: 4) {
                if BuildFlavor.current.canManageSources {
                    Label("還沒有這個更新源", systemImage: "questionmark.circle").font(.subheadline.weight(.medium))
                    Text(list.absoluteString).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    Text("要安裝的話，先到「設定 → 更新源」新增它（會要你確認它的公鑰），再開一次連結。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Label("App Store 版不能安裝這個插件", systemImage: "questionmark.circle").font(.subheadline.weight(.medium))
                }
            }
        case .off(let source):
            Label("更新源「\(source.name)」停用了。到「設定 → 更新源」打開它。", systemImage: "questionmark.circle")
                .font(.callout).foregroundStyle(.secondary)
        case .loading:
            HStack { ProgressView(); Text("正在讀取…").foregroundStyle(.secondary) }
        case .failed(_, let error):
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.red)
        case .missing(_, let id):
            Label("找不到插件 \(id)", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary)
        case .found(let source, let entry):
            VStack(alignment: .leading, spacing: 8) {
                OfferRow(offer: .init(entry: entry, source: source))
                if let description = entry.description, !description.isEmpty {
                    Text(description).font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("權限").font(.caption.weight(.medium))
                    Text(Self.permissions(entry)).font(.caption).foregroundStyle(.secondary)
                }
                Text("作者：\(entry.author)・版本 \(entry.version)").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private static func permissions(_ entry: MarketEntry) -> String {
        guard let permissions = try? entry.reviewedPermissions() else { return "（無法讀取）" }
        return permissions.summary
    }
}
