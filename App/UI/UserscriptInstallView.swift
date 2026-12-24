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
                    LabeledContent("Name", value: manifest.name)
                    LabeledContent("Version", value: request.replacing.map { "\($0.manifest.version) \u{2192} \(manifest.version)" } ?? manifest.version)
                    if let author = manifest.author { LabeledContent("Author", value: author) }
                    if let origin = request.origin { LabeledContent("Origin", value: origin.host ?? origin.absoluteString) }
                    if let summary = manifest.summary { Text(summary).font(.callout) }
                } footer: {
                    Text("Nobody has reviewed this script; install it only if you trust its author.")
                }
                // `@antifeature` and the like, before installing (as Tampermonkey shows them).
                if let info = manifest.userscript { UserscriptInfoSection(info: info) }
                if !request.changes.isEmpty {
                    Section("New in This Update") {
                        ForEach(request.changes, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    }
                }
                Section("Sites It Runs On") {
                    if rules.isEmpty { Text("None (doesn't run by itself)").foregroundStyle(.secondary) }
                    ForEach(rules, id: \.self) { Text($0).font(.callout.monospaced()) }
                    ForEach(excluded, id: \.self) { Text("Except \($0)").font(.callout.monospaced()).foregroundStyle(.secondary) }
                }
                Section {
                    if grants.isEmpty { Text("Only changes how pages look and what they show").foregroundStyle(.secondary) }
                    ForEach(grants, id: \.self) { Text($0).font(.callout.monospaced()) }
                } header: {
                    Text("Functions (@grant)")
                }
                if !hosts.isEmpty {
                    Section("Can Connect To") {
                        ForEach(hosts, id: \.self) { Text($0 == "*" ? L("any site") : $0).font(.callout.monospaced()) }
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
                        Text("External Files (Fetched Once, Now)")
                    } footer: {
                        Text("A file without a fixed hash may have been replaced by its site.")
                    }
                }
                if let unsupported = manifest.unsupported, !unsupported.isEmpty {
                    Section("Parts Not Used") { ForEach(unsupported, id: \.self) { Text($0).font(.callout) } }
                }
            }
            .windowTitle(request.replacing == nil ? "Install Script" : "Update Script")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.replacing == nil ? "Install" : "Update") {
                        model.userscriptInstaller.confirm(request)
                        dismiss()
                    }
                }
            }
        }
        .onDisappear { model.userscriptInstaller.released(request) }
    }

    static func pin(_ file: UserscriptPacker.File) -> String {
        if file.kind == "@icon" { return L("Only for display") }
        switch file.pin {
        case .integrity: return L("Hash matches (SRI in the address)")
        case .registry: return L("Hash matches")
        case .none: return L("No fixed hash")
        }
    }
}
#endif
