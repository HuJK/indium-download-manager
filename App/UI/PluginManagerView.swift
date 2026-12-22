import SwiftUI
import UniformTypeIdentifiers
import DMCore
import DMMarket

/// 插件管理 (from the plugins tab): the installed plugins, to update, turn off and remove; pull down to
/// fetch the update sources' lists again. Plugins that are not installed only show up in a search, or
/// when the user turned on 「顯示未安裝的插件」 in the settings, as one list of every source (user decision
/// 2026-12-22: it should not feel like a store). Lists are signature-checked; bundles are hash-checked.
struct PluginManagerView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var settingsFor: InstalledPlugin?
    @State private var removing: InstalledPlugin?
    #if !STORE_BUILD
    @State private var importing = false
    @State private var importError: String?
    #endif

    private var query: String { search.trimmingCharacters(in: .whitespaces) }

    private func matches(_ texts: [String?]) -> Bool {
        query.isEmpty || texts.contains { $0?.localizedCaseInsensitiveContains(query) == true }
    }

    private var installed: [InstalledPlugin] {
        model.plugins.plugins.filter { matches([$0.manifest.name, $0.manifest.summary, $0.manifest.author, $0.manifest.id]) }
    }

    /// Whether plugins that are not installed belong on the screen now.
    private var looksFurther: Bool { model.showsUninstalled || (!query.isEmpty && model.searchesUninstalled) }

    private var uninstalled: [PluginOffer] {
        guard looksFurther else { return [] }
        return model.markets.uninstalled.filter { matches([$0.entry.name, $0.entry.summary, $0.entry.author, $0.entry.id]) }
    }

    var body: some View {
        let installed = installed, uninstalled = uninstalled, updates = model.markets.updates
        List {
            if let focus = model.markets.focus(model.marketFocus) {
                Section("網頁上的安裝連結") { MarketFocusView(focus: focus) }
            }
            if !installed.isEmpty {
                Section {
                    ForEach(installed) { plugin in
                        InstalledRow(plugin: plugin, update: updates[plugin.id]) { settingsFor = plugin }
                            .swipeActions {
                                if !plugin.builtin {
                                    // Not `role: .destructive`: the row would go before the user confirmed.
                                    Button { removing = plugin } label: { Label("移除", systemImage: "trash") }.tint(.red)
                                }
                            }
                    }
                } header: {
                    if !uninstalled.isEmpty { Text("已安裝") }
                }
            }
            if !uninstalled.isEmpty {
                Section("未安裝") { ForEach(uninstalled) { OfferRow(offer: $0) } }
            }
            Section {
                if let nothing = nothing(installed.isEmpty && uninstalled.isEmpty, uninstalled.isEmpty) {
                    Text(nothing).foregroundStyle(.secondary)
                }
                #if !STORE_BUILD
                if let importError { Text(importError).foregroundStyle(.red) }
                #endif
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.markets.failures, id: \.name) { failure in
                        Text(BuildFlavor.current.canManageSources ? "「\(failure.name)」：\(failure.text)" : failure.text)
                    }
                }
            }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜尋插件")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle("插件管理")
        .navigationBarTitleDisplayMode(.inline)
        #if !STORE_BUILD
        .toolbar {
            if model.markets.allowsUnsigned {
                ToolbarItem(placement: .primaryAction) {
                    Button { importing = true } label: { Image(systemName: "folder.badge.plus") }
                        .accessibilityLabel("從資料夾或 .user.js 安裝插件")
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.folder, .javaScript]) { installLocal($0) }
        #endif
        .refreshable { await model.markets.refresh() }
        // Every time the screen opens, so revocations reach the app (user decision 2026-12-20).
        .task { await model.markets.refresh() }
        .sheet(item: $settingsFor, onDismiss: { Task { await model.refreshAllAccounts() } }) { PluginSettingsView(plugin: $0) }
        .removePluginAlert($removing)
        .onDisappear { model.marketFocus = nil }
    }

    /// What to say when there is nothing (more) to show.
    private func nothing(_ empty: Bool, _ noneFurther: Bool) -> String? {
        guard !model.markets.loading else { return nil }
        if !query.isEmpty {
            guard empty else { return nil }
            return looksFurther ? "沒有符合的插件" : "已安裝的裡面沒有符合的。到「設定」打開「搜尋未安裝的插件」，可以找還沒安裝的"
        }
        guard model.showsUninstalled, noneFurther else { return nil }
        let hasSource = model.markets.sources.contains { $0.isEnabled && !$0.isUnsigned }
        return hasSource ? "沒有其他可以安裝的插件" : "沒有開著的更新源。到「設定 → 更新源」新增或打開"
    }
}

/// An installed plugin: its update, on and off. Tapping it opens its settings.
private struct InstalledRow: View {
    @Environment(AppModel.self) private var model
    let plugin: InstalledPlugin
    let update: PluginOffer?
    let onOpen: () -> Void

    var body: some View {
        let enabled = model.plugins.isEnabled(plugin.id)
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    PluginIcon(plugin: plugin)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(plugin.manifest.name).font(.body.weight(.medium)).foregroundStyle(.primary)
                        Text(update.map { "\(plugin.manifest.version) → \($0.entry.version)" } ?? plugin.manifest.version)
                            .font(.caption).foregroundStyle(.secondary)
                        if let warning = model.markets.revocationMessage(plugin) {
                            Text(warning).font(.caption).foregroundStyle(.red).lineLimit(3)
                        }
                        if plugin.namespace == OfficialSource.unsigned.id { Chip(text: "未簽名", color: .orange) }
                    }
                }
                .opacity(enabled ? 1 : 0.55)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let update { OfferButton(offer: update) }
            if plugin.builtin {
                Text("內建").font(.caption).foregroundStyle(.secondary)
            } else {
                Toggle("啟用「\(plugin.manifest.name)」", isOn: Binding(get: { enabled }, set: { model.setEnabled(plugin, $0) }))
                    .labelsHidden()
            }
        }
        .padding(.vertical, 2)
    }
}

extension View {
    /// Asks before a plugin and its data go.
    func removePluginAlert(_ plugin: Binding<InstalledPlugin?>, onRemoved: @escaping () -> Void = {}) -> some View {
        modifier(RemovePluginAlert(plugin: plugin, onRemoved: onRemoved))
    }
}

private struct RemovePluginAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var plugin: InstalledPlugin?
    let onRemoved: () -> Void

    func body(content: Content) -> some View {
        content.alert("移除「\(plugin?.manifest.name ?? "")」？",
                      isPresented: Binding(get: { plugin != nil }, set: { if !$0 { plugin = nil } }), presenting: plugin) { plugin in
            Button("移除", role: .destructive) {
                onRemoved()
                model.uninstall(plugin)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("它的設定、登入和儲存的資料會一起刪除。下載好的檔案會留著。")
        }
    }
}

#if !STORE_BUILD
extension PluginManagerView {
    /// Full build only: install an unreviewed plugin folder (ours, or a bare Gopeed extension), or a
    /// single userscript (`.user.js`, plan section 14).
    private func installLocal(_ result: Result<URL, Error>) {
        importError = nil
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
                // After the file window has gone, so the install window can open.
                Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    model.userscriptInstaller.offer(source: source, fileName: name)
                }
                return
            }
            let plugin = try model.plugins.install(from: folder, namespace: "local")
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
    let offer: PluginOffer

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
    let offer: PluginOffer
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
