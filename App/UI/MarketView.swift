import SwiftUI
import UniformTypeIdentifiers
import DMCore
import DMMarket

/// Browse every configured market. Indexes are signature-checked; bundles are hash-checked.
/// Opened with + on the Plugins tab.
struct MarketView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var installing: String?
    /// A downloaded plugin whose permissions the user is looking at.
    @State private var prepared: MarketService.Prepared?
    #if !STORE_BUILD
    @State private var importing = false
    @State private var importError: String?
    #endif

    var body: some View {
        NavigationStack {
            List {
                if let focus = model.markets.focus(model.marketFocus) {
                    Section {
                        MarketFocusView(focus: focus, installing: $installing, prepared: $prepared)
                    } header: {
                        Text("網頁上的安裝連結")
                    }
                }
                ForEach(model.markets.sources) { source in
                    Section {
                        if let error = model.markets.errors[source.id] {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(.red)
                        }
                        if let index = model.markets.indexes[source.id] {
                            // Pulled plugins stay in the index; only the installed ones are shown.
                            let shown = index.plugins.filter {
                                $0.isInstallable || model.markets.installed($0, from: source) != nil
                            }
                            if shown.isEmpty {
                                Text("這個目錄目前沒有插件").foregroundStyle(.secondary)
                            }
                            ForEach(shown, id: \.id) { entry in
                                MarketEntryRow(entry: entry, source: source, installing: $installing, prepared: $prepared)
                            }
                        } else if model.markets.errors[source.id] == nil {
                            Text("下拉以載入").foregroundStyle(.secondary)
                        }
                    } header: {
                        HStack {
                            Text(source.name)
                            if !source.builtin { Chip(text: "第三方目錄", color: .orange) }
                        }
                    }
                }
                #if !STORE_BUILD
                Section {
                    Button { importing = true } label: {
                        Label("從資料夾或 .user.js 安裝插件", systemImage: "folder.badge.plus")
                    }
                    if let importError { Text(importError).font(.callout).foregroundStyle(.red) }
                } header: {
                    Text("開發者模式")
                } footer: {
                    Text("安裝自己的插件資料夾、只有 manifest.json 的 Gopeed 擴充，或一個使用者腳本（.user.js）。這些插件沒有經過審核。")
                }
                #endif
            }
            .navigationTitle("插件目錄")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            #if !STORE_BUILD
            .fileImporter(isPresented: $importing, allowedContentTypes: [.folder, .javaScript]) { installLocal($0) }
            #endif
            .sheet(item: $prepared) { MarketInstallView(prepared: $0) }
            .refreshable { await model.markets.refresh() }
            // Every time the screen opens, so revocations reach the app (user decision 2026-12-20).
            .task { await model.markets.refresh() }
            .banner(offset: 20)
            .overlay {
                if model.markets.loading && model.markets.indexes.isEmpty { ProgressView() }
            }
        }
    }
}

#if !STORE_BUILD
extension MarketView {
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

private struct MarketEntryRow: View {
    @Environment(AppModel.self) private var model
    let entry: MarketEntry
    let source: MarketSource
    @Binding var installing: String?
    @Binding var prepared: MarketService.Prepared?

    @State private var failure: String?

    private var key: String { "\(source.id)/\(entry.id)" }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "puzzlepiece.extension")
                .font(.title2).foregroundStyle(.blue)
                .frame(width: 40, height: 40)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.name).font(.body.weight(.medium))
                    Text(entry.version).font(.caption).foregroundStyle(.secondary)
                }
                Text(entry.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if !entry.isInstallable, let reason = entry.revocationReason {
                    Text(reason).font(.caption).foregroundStyle(.red).lineLimit(3)
                }
                HStack(spacing: 4) {
                    ForEach(entry.envs, id: \.self) { Chip(text: $0, color: .blue) }
                    if let compat = entry.compat { Chip(text: compat, color: .purple) }
                    if let chip = entry.releaseChip { Chip(text: chip, color: entry.release.matchesSource ? .green : .orange) }
                }
            }
            Spacer()
            action
        }
        .padding(.vertical, 2)
        .alert("沒有安裝", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好") {}
        } message: {
            Text(failure ?? "")
        }
    }

    @ViewBuilder
    private var action: some View {
        let installed = model.markets.installed(entry, from: source)
        if !entry.isInstallable {
            Text(entry.isDelisted ? "已下架" : "已撤銷").font(.caption).foregroundStyle(.red)
        } else if !model.markets.isSupported(entry) {
            Text("此版本不支援").font(.caption).foregroundStyle(.secondary)
        } else if installing == key {
            ProgressView()
        } else if let installed, installed.manifest.version == entry.version {
            Text("已安裝").font(.caption).foregroundStyle(.secondary)
        } else if let installed, MarketEntry.compareVersions(entry.version, installed.manifest.version) == .orderedAscending {
            Text("已安裝較新的版本").font(.caption).foregroundStyle(.secondary)
        } else {
            Button(installed == nil ? "安裝" : "更新") { install() }
                .buttonStyle(.bordered)
        }
    }

    private func install() {
        installing = key
        Task {
            do {
                let ready = try await model.markets.prepare(entry, from: source)
                if ready.needsAnswer {
                    prepared = ready
                } else {
                    try model.markets.finish(ready)
                    model.showBanner("已更新：\(entry.name) \(entry.version)")
                }
            } catch {
                // An alert: why an update is refused (another author) is worth reading.
                failure = error.marketText
            }
            installing = nil
        }
    }
}

/// What a market page's install link points at: the plugin with its permissions, or why it can't
/// be installed. Nothing is installed until the user taps 安裝.
private struct MarketFocusView: View {
    @Environment(AppModel.self) private var model
    let focus: MarketService.Focus
    @Binding var installing: String?
    @Binding var prepared: MarketService.Prepared?

    var body: some View {
        switch focus {
        case .unknownMarket(let list):
            VStack(alignment: .leading, spacing: 4) {
                Label("這個插件目錄還沒加入", systemImage: "questionmark.circle").font(.subheadline.weight(.medium))
                Text(list.absoluteString).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                Text(BuildFlavor.current.canManageMarkets
                     ? "要安裝的話，先到「設定 → 插件目錄管理」加入這個目錄（會要你確認它的公鑰），再開一次連結。"
                     : "App Store 版只能從官方插件目錄安裝。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .loading(let source):
            HStack { ProgressView(); Text("正在讀取「\(source.name)」") .foregroundStyle(.secondary) }
        case .failed(let source, let error):
            Label("讀不到「\(source.name)」：\(error)", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.red)
        case .missing(let source, let id):
            Label("「\(source.name)」裡沒有 \(id)", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary)
        case .found(let source, let entry):
            VStack(alignment: .leading, spacing: 8) {
                MarketEntryRow(entry: entry, source: source, installing: $installing, prepared: $prepared)
                if let description = entry.description, !description.isEmpty {
                    Text(description).font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("權限").font(.caption.weight(.medium))
                    Text(Self.permissions(entry)).font(.caption).foregroundStyle(.secondary)
                }
                Text("來源：\(source.name)・作者：\(entry.author)").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private static func permissions(_ entry: MarketEntry) -> String {
        guard let permissions = try? entry.reviewedPermissions() else { return "（無法讀取）" }
        return permissions.summary
    }
}
