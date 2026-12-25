#if !STORE_BUILD
import SwiftUI
import DMCore
import DMMarket

/// Settings > Sources (the full build only; the App Store build has one fixed source and no such page): where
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
                            Button { removing = source } label: { Label("Delete", systemImage: "trash") }.tint(.red).labelStyle(.iconOnly)
                        }
                }
                .onMove { from, to in
                    var ids = model.markets.sources.map(\.id)
                    ids.move(fromOffsets: from, toOffset: to)
                    model.markets.reorder(ids)
                }
                if model.markets.sources.isEmpty {
                    Text("There are no sources, so plug-ins can't be installed or updated. Tap + at the top right to add one.").foregroundStyle(.secondary)
                }
            } footer: {
                Text("For plug-ins of the same name, the source higher in the list is used.")
            }
        }
        .navigationTitle("Sources")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The handles to change the order.
            ToolbarItem(placement: .primaryAction) { if model.markets.sources.count > 1 { EditButton() } }
            ToolbarItem(placement: .primaryAction) {
                Button { model.addingSource = AddSourceRequest() } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add Source")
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
                    Text(source.indexURL?.absoluteString ?? L("From a folder or .user.js; not reviewed"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if source.isEnabled, let error = model.markets.errors[source.id] {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle("Enable \"\(source.name)\"", isOn: Binding(get: { source.isEnabled }, set: { model.markets.setEnabled(source, $0) }))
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
                    Toggle("Enabled", isOn: Binding(get: { source.isEnabled }, set: { model.markets.setEnabled(source, $0) }))
                    if let url = source.indexURL {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Address")
                            Text(url.absoluteString).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Public Key Fingerprint")
                            Text(source.market?.keyFingerprint ?? L("Invalid")).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    if let index {
                        LabeledContent("Plug-ins", value: L("\(index.installablePlugins.count)"))
                        LabeledContent("List Updated", value: index.generatedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                } footer: {
                    if source.isUnsigned {
                        Text("Nobody has reviewed these plug-ins; install only what you trust.")
                    } else if let error = model.markets.errors[id] {
                        Text(error).foregroundStyle(.red)
                    }
                }
                if !installed.isEmpty {
                    Section("Plug-ins Installed from Here") {
                        ForEach(installed) { LabeledContent($0.manifest.name, value: $0.manifest.version) }
                    }
                }
                Section { Button("Delete Source", role: .destructive) { removing = source } }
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
        content.alert("Delete \"\(source?.name ?? "")\"?", isPresented: Binding(get: { source != nil }, set: { if !$0 { source = nil } }),
                      presenting: source) { source in
            Button("Delete", role: .destructive) {
                model.markets.remove(source)
                onRemoved()
            }
            Button("Cancel", role: .cancel) {}
        } message: { source in
            let count = model.plugins.plugins.filter { $0.namespace == source.id }.count
            Text(count == 0 ? "You can add it back later."
                 : "\(count) plug-ins installed from it become \"Delisted\": they still work but can't be installed again or updated. Adding the source back restores them.")
        }
    }
}

/// The Add Source window is open; `text` is filled in when a directory's page linked to it.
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
                    Section("Default Sources") {
                        ForEach(model.markets.missingPresets) { preset in
                            HStack {
                                Text(preset.name)
                                Spacer()
                                Button("Add Back") { add(preset) }.buttonStyle(.bordered)
                            }
                        }
                    }
                }
                Section {
                    TextField("https://...", text: $text, axis: .vertical)
                        .keyboardType(.URL).submitLabel(.search).onSubmit(look)
                    if needsKey {
                        TextField("Public Key (base64)", text: $key, axis: .vertical).font(.callout.monospaced())
                    }
                    if looking {
                        ProgressView()
                    } else {
                        Button("Find", action: look).disabled(address == nil)
                    }
                } header: {
                    Text("Address")
                } footer: {
                    if let failure {
                        Text(failure).foregroundStyle(.red)
                    } else {
                        Text("Paste the address of a plug-in directory, or of its list (.json).")
                    }
                }
                ForEach(found, id: \.source.id) { item in
                    Section {
                        LabeledContent("Name", value: item.source.name)
                        LabeledContent("Plug-ins", value: L("\(item.plugins)"))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Public Key Fingerprint")
                            Text(item.source.market?.keyFingerprint ?? L("Invalid")).font(.callout.monospaced()).textSelection(.enabled)
                        }
                        Button("Add This Source") { add(item.source) }
                    } footer: {
                        Text("Compare this with the fingerprint its operator publishes. Plug-ins are reviewed by the operator of this source, not by Indium.")
                    }
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("Add Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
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
                    model.showBanner(L("Source added: \(source.name)"))
                    dismiss()
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
#endif
