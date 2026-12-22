import SwiftUI
import DMCore

struct PluginsView: View {
    @Environment(AppModel.self) private var model
    @State private var settingsFor: InstalledPlugin?
    /// The 插件管理 page is open.
    @State private var managing = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.plugins.plugins) { plugin in
                    PluginRow(plugin: plugin, revoked: model.markets.revocationNote(plugin),
                              reason: model.plugins.revocationReason(plugin.id),
                              enabled: model.plugins.isEnabled(plugin.id),
                              needs: model.plugins.missingSettings(for: plugin.id) + model.accountsNeedingLogin(plugin)) {
                        model.run(plugin)
                    } onSettings: {
                        settingsFor = plugin
                    }
                }
            }
            .navigationTitle("插件")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    let updates = model.markets.updates.count
                    Button { managing = true } label: {
                        HStack(spacing: 5) {
                            Text("管理")
                            if updates > 0 {
                                Text("\(updates)").font(.caption2.weight(.semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 6).padding(.vertical, 1).background(.red, in: Capsule())
                            }
                        }
                    }
                    .accessibilityLabel(updates > 0 ? "插件管理，\(updates) 個可以更新" : "插件管理")
                }
            }
            .navigationDestination(isPresented: $managing) { PluginManagerView() }
            .sheet(item: $settingsFor, onDismiss: { Task { await model.refreshAllAccounts() } }) { plugin in
                PluginSettingsView(plugin: plugin)
            }
            .task { await model.refreshAllAccounts() }
            .task { await model.markets.refreshIfOld() }
            // A directory page's install link.
            .task(id: model.marketFocus) { if model.marketFocus != nil { managing = true } }
        }
    }
}

private struct PluginRow: View {
    let plugin: InstalledPlugin
    /// It was pulled, or its update source was removed ("已下架", "版本已撤銷"); it still runs.
    let revoked: String?
    /// The market's reason, shown under the summary (the chip says what happened).
    let reason: String?
    let enabled: Bool
    /// Required settings not filled in (plan section 6: the plugin "needs setting up").
    let needs: [PluginField]
    let onRun: () -> Void
    let onSettings: () -> Void

    private var runnable: Bool { plugin.manifest.mainPage != nil || plugin.manifest.operation?.browser != nil }

    var body: some View {
        HStack(spacing: 12) {
            PluginIcon(plugin: plugin)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(plugin.manifest.name).font(.body.weight(.medium))
                    Text(plugin.manifest.version).font(.caption).foregroundStyle(.secondary)
                }
                if let summary = plugin.manifest.summary {
                    Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if let reason {
                    Text(reason).font(.caption).foregroundStyle(.red).lineLimit(3)
                }
                HStack(spacing: 4) {
                    if plugin.namespace == OfficialSource.unsigned.id { Chip(text: "未簽名", color: .orange) }
                    ForEach(partLabels, id: \.self) { Chip(text: $0, color: .blue) }
                    if let revoked { Chip(text: revoked, color: .red) }
                    if !enabled { Chip(text: "已停用", color: .gray) }
                    if enabled, !needs.isEmpty {
                        Chip(text: needs.contains { $0.kind == .account } ? "需要登入" : "需要設定", color: .orange)
                    }
                }
            }
            Spacer()
            if !plugin.builtin || plugin.manifest.settings?.isEmpty == false || plugin.manifest.operation?.browser != nil {
                Button(action: onSettings) { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("設定")
            }
            if runnable {
                Button("執行", action: onRun)
                    .buttonStyle(.borderedProminent)
                    .disabled(!enabled)
            }
        }
        .padding(.vertical, 2)
        .opacity(enabled ? 1 : 0.55)
    }

    private var partLabels: [String] {
        let manifest = plugin.manifest
        var labels: [String] = []
        if manifest.type == .daemon { labels.append("守護進程") }
        if manifest.type == .script { labels.append("附加腳本") }
        if manifest.website != nil { labels.append("網站") } else if manifest.mainPage != nil { labels.append("介面") }
        if manifest.operation?.browser != nil { labels.append("瀏覽器") }
        if manifest.accepts != nil { labels.append("解析") }
        if manifest.engine != nil { labels.append("引擎") }
        if manifest.isGopeedCompat { labels.append("Gopeed") }
        if manifest.isUserscriptCompat { labels.append("使用者腳本") }
        return labels
    }
}

struct Chip: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: Capsule())
    }
}

struct PluginIcon: View {
    let plugin: InstalledPlugin

    var body: some View {
        Group {
            if let name = plugin.manifest.icon,
               let image = UIImage(contentsOfFile: plugin.directory.appendingPathComponent(name).path) {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: plugin.manifest.showsWebsites ? "safari" : "puzzlepiece.extension")
                    .font(.title2)
                    .foregroundStyle(.blue)
            }
        }
        .frame(width: 40, height: 40)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 9))
    }
}
