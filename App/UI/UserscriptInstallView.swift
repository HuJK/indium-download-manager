#if !STORE_BUILD
import SwiftUI
import DMCore
import DMMarket

/// What a side-loaded userscript does, before the user says yes (plan section 14): the facts a
/// market reviewer would see, since no one reviewed it.
struct UserscriptInstallView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: UserscriptInstallRequest

    private var manifest: PluginManifest { request.manifest }
    /// As the script wrote them (`@match`, `@include`), not as the app converted them.
    private var rules: [String] { request.prepared.meta.values("match") + request.prepared.meta.values("include") }
    private var excluded: [String] { request.prepared.meta.values("exclude-match") + request.prepared.meta.values("exclude") }
    private var grants: [String] { (manifest.userscript?.grants ?? []).filter { $0 != "none" } }
    private var hosts: [String] { manifest.permissions.network.map(\.raw) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("名稱", value: manifest.name)
                    LabeledContent("版本", value: request.replacing.map { "\($0.manifest.version) → \(manifest.version)" } ?? manifest.version)
                    if let author = manifest.author { LabeledContent("作者", value: author) }
                    if let origin = request.origin { LabeledContent("來源", value: origin.host ?? origin.absoluteString) }
                    if let summary = manifest.summary { Text(summary).font(.callout) }
                } footer: {
                    Text("這個腳本沒有經過插件目錄審核。請確認你信任它的作者再安裝。")
                }
                // `@antifeature` and the like, before installing (as Tampermonkey shows them).
                if let info = manifest.userscript { UserscriptInfoSection(info: info) }
                if !request.changes.isEmpty {
                    Section("這次更新多要的") {
                        ForEach(request.changes, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    }
                }
                Section("執行的網站") {
                    if rules.isEmpty { Text("沒有（不會自己執行）").foregroundStyle(.secondary) }
                    ForEach(rules, id: \.self) { Text($0).font(.callout.monospaced()) }
                    ForEach(excluded, id: \.self) { Text("除了 " + $0).font(.callout.monospaced()).foregroundStyle(.secondary) }
                }
                Section {
                    if grants.isEmpty { Text("只改網頁的外觀和內容").foregroundStyle(.secondary) }
                    ForEach(grants, id: \.self) { Text($0).font(.callout.monospaced()) }
                } header: {
                    Text("功能（@grant）")
                }
                if !hosts.isEmpty {
                    Section("可以連到") {
                        ForEach(hosts, id: \.self) { Text($0 == "*" ? "任何網站" : $0).font(.callout.monospaced()) }
                    }
                }
                if !request.prepared.files.isEmpty {
                    Section {
                        ForEach(Array(request.prepared.files.enumerated()), id: \.offset) { _, file in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.kind).font(.caption.weight(.semibold))
                                Text(file.url).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle)
                                HStack {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                                    Text(Self.pin(file)).foregroundStyle(file.pin == .none && file.kind != "@icon" ? .orange : .green)
                                }
                                .font(.caption2)
                            }
                        }
                    } header: {
                        Text("外部檔案（現在抓一次）")
                    } footer: {
                        Text("之後不會再抓，更新腳本時才重抓。沒有固定雜湊的檔案，內容可能被網站換掉。")
                    }
                }
                if let unsupported = manifest.unsupported, !unsupported.isEmpty {
                    Section("用不到的部分") { ForEach(unsupported, id: \.self) { Text($0).font(.callout) } }
                }
            }
            .navigationTitle(request.replacing == nil ? "安裝腳本" : "更新腳本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.replacing == nil ? "安裝" : "更新") {
                        model.userscriptInstaller.confirm(request)
                        dismiss()
                    }
                }
            }
        }
        .onDisappear { model.userscriptInstaller.released(request) }
    }

    static func pin(_ file: UserscriptPacker.File) -> String {
        if file.kind == "@icon" { return "只拿來顯示" }
        switch file.pin {
        case .integrity: return "雜湊相符（網址裡的 SRI）"
        case .registry: return "雜湊相符"
        case .none: return "沒有固定雜湊"
        }
    }
}
#endif
