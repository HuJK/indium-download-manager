#if !STORE_BUILD
import SwiftUI
import DMCore
import DMMarket

/// 設定 → 更新源 (the full build only; the App Store build has one fixed source and no such page): where
/// plugins are installed and updated from, one line each, all equal (user decision 2026-12-22).
struct SourcesView: View {
    @Environment(AppModel.self) private var model
    @State private var shown: UpdateSource?
    @State private var removing: UpdateSource?

    var body: some View {
        List {
            Section {
                ForEach(model.markets.sources) { source in
                    SourceRow(source: source) { shown = source }
                        .swipeActions {
                            // Not `role: .destructive`: the row would go before the user confirmed.
                            Button { removing = source } label: { Label("刪除", systemImage: "trash") }.tint(.red)
                        }
                }
                .onMove { from, to in
                    var ids = model.markets.sources.map(\.id)
                    ids.move(fromOffsets: from, toOffset: to)
                    model.markets.reorder(ids)
                }
                if model.markets.sources.isEmpty {
                    Text("沒有更新源，所以不能安裝或更新插件。按右上角的 + 新增。").foregroundStyle(.secondary)
                }
            } footer: {
                Text("插件只從這裡安裝和更新。停用的更新源不列出插件，也不檢查更新。刪除更新源，從它安裝的插件會變成「已下架」。\n同名的插件，用排在前面的更新源的；按「編輯」可以調整順序。")
            }
        }
        .navigationTitle("更新源")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The handles to change the order.
            ToolbarItem(placement: .primaryAction) { if model.markets.sources.count > 1 { EditButton() } }
            ToolbarItem(placement: .primaryAction) {
                Button { model.addingSource = AddSourceRequest() } label: { Image(systemName: "plus") }
                    .accessibilityLabel("新增更新源")
            }
        }
        .refreshable { await model.markets.refresh() }
        .task { await model.markets.refresh() }
        .navigationDestination(item: $shown) { SourceDetailView(id: $0.id) }
        .removeSourceAlert($removing)
    }
}

private struct SourceRow: View {
    @Environment(AppModel.self) private var model
    let source: UpdateSource
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(source.name).font(.body.weight(.medium)).foregroundStyle(.primary)
                    Text(source.indexURL?.absoluteString ?? "從資料夾或 .user.js 安裝，沒有人審核過")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if source.isEnabled, let error = model.markets.errors[source.id] {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle("啟用「\(source.name)」", isOn: Binding(get: { source.isEnabled }, set: { model.markets.setEnabled(source, $0) }))
                .labelsHidden()
        }
        .padding(.vertical, 2)
        .opacity(source.isEnabled ? 1 : 0.55)
    }
}

private struct SourceDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let id: String
    @State private var removing: UpdateSource?

    var body: some View {
        if let source = model.markets.sources.first(where: { $0.id == id }) {
            let index = model.markets.indexes[id], installed = model.plugins.plugins.filter { $0.namespace == id }
            List {
                Section {
                    Toggle("啟用", isOn: Binding(get: { source.isEnabled }, set: { model.markets.setEnabled(source, $0) }))
                    if let url = source.indexURL {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("網址")
                            Text(url.absoluteString).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("公鑰指紋")
                            Text(source.market?.keyFingerprint ?? "無效").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    if let index {
                        LabeledContent("插件", value: "\(index.installablePlugins.count) 個")
                        LabeledContent("清單更新於", value: index.generatedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                } footer: {
                    if source.isUnsigned {
                        Text("自己的插件資料夾、Gopeed 擴充和使用者腳本（.user.js）。沒有簽章，也沒有人審核過，請只安裝你信任的。")
                    } else if let error = model.markets.errors[id] {
                        Text(error).foregroundStyle(.red)
                    } else {
                        Text("清單的簽章要和這把公鑰相符，App 才會採用。")
                    }
                }
                if !installed.isEmpty {
                    Section("從這裡安裝的插件") {
                        ForEach(installed) { LabeledContent($0.manifest.name, value: $0.manifest.version) }
                    }
                }
                Section { Button("刪除更新源", role: .destructive) { removing = source } }
            }
            .navigationTitle(source.name)
            .navigationBarTitleDisplayMode(.inline)
            .removeSourceAlert($removing) { dismiss() }
        }
    }
}

private extension View {
    func removeSourceAlert(_ source: Binding<UpdateSource?>, onRemoved: @escaping () -> Void = {}) -> some View {
        modifier(RemoveSourceAlert(source: source, onRemoved: onRemoved))
    }
}

private struct RemoveSourceAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var source: UpdateSource?
    let onRemoved: () -> Void

    func body(content: Content) -> some View {
        content.alert("刪除「\(source?.name ?? "")」？", isPresented: Binding(get: { source != nil }, set: { if !$0 { source = nil } }),
                      presenting: source) { source in
            Button("刪除", role: .destructive) {
                model.markets.remove(source)
                onRemoved()
            }
            Button("取消", role: .cancel) {}
        } message: { source in
            let count = model.plugins.plugins.filter { $0.namespace == source.id }.count
            Text(count == 0 ? "之後可以再加回來。"
                 : "從它安裝的 \(count) 個插件會變成「已下架」：還能用，但不能再安裝或更新。把更新源加回來就恢復。")
        }
    }
}

/// The 新增更新源 window is open; `text` is filled in when a directory's page linked to it.
struct AddSourceRequest: Identifiable {
    let id = UUID()
    var text = ""
}

/// One line to paste, like adding a source to a side-loading store. The app looks what is there and checks
/// the signature; the user compares the key's fingerprint and adds it.
struct AddSourceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: AddSourceRequest
    @State private var text = ""
    @State private var key = ""
    @State private var needsKey = false
    @State private var found: [(source: UpdateSource, plugins: Int)] = []
    @State private var failure: String?
    @State private var looking = false

    var body: some View {
        NavigationStack {
            Form {
                if !model.markets.missingPresets.isEmpty {
                    Section("預設的更新源") {
                        ForEach(model.markets.missingPresets) { preset in
                            HStack {
                                Text(preset.name)
                                Spacer()
                                Button("加回") { add(preset) }.buttonStyle(.bordered)
                            }
                        }
                    }
                }
                Section {
                    TextField("https://…", text: $text, axis: .vertical)
                        .keyboardType(.URL).submitLabel(.search).onSubmit(look)
                    if needsKey {
                        TextField("公鑰（base64）", text: $key, axis: .vertical).font(.callout.monospaced())
                    }
                    if looking {
                        ProgressView()
                    } else {
                        Button("尋找", action: look).disabled(address == nil)
                    }
                } header: {
                    Text("網址")
                } footer: {
                    if let failure {
                        Text(failure).foregroundStyle(.red)
                    } else {
                        Text("貼上插件目錄的網址，或它的清單（.json）的網址。")
                    }
                }
                ForEach(found, id: \.source.id) { item in
                    Section {
                        LabeledContent("名稱", value: item.source.name)
                        LabeledContent("插件", value: "\(item.plugins) 個")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("公鑰指紋")
                            Text(item.source.market?.keyFingerprint ?? "無效").font(.callout.monospaced()).textSelection(.enabled)
                        }
                        Button("新增這個更新源") { add(item.source) }
                    } footer: {
                        Text("請和經營者公布的指紋比對。插件由這個更新源的經營者審核，不是 Indium。之後清單改用別的公鑰簽章，App 不會採用。")
                    }
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("新增更新源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("關閉") { dismiss() } } }
            .onChange(of: text) { found = []; needsKey = false; failure = nil }
            .task {
                guard text.isEmpty, !request.text.isEmpty else { return }
                text = SourceAddress(request.text)?.text ?? request.text
                look()
            }
        }
    }

    private var address: SourceAddress? {
        guard var address = SourceAddress(text) else { return nil }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if needsKey, !key.isEmpty {
            guard MarketSource.fingerprint(ofPublicKey: key) != nil else { return nil }
            address.publicKey = key
        }
        return address
    }

    private func look() {
        guard let address, !looking else { return }
        looking = true
        failure = nil
        Task {
            do {
                found = try await model.markets.find(address)
            } catch {
                if error as? SourceAddressError == .keyNeeded { needsKey = true }
                failure = error.marketText
            }
            looking = false
        }
    }

    private func add(_ source: UpdateSource) {
        Task {
            do {
                try await model.markets.add(source)
                // A site may have several lists: the window stays for the others.
                found.removeAll { $0.source.id == source.id }
                if found.isEmpty {
                    model.showBanner("已新增更新源：\(source.name)")
                    dismiss()
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
#endif
