import SwiftUI
import UniformTypeIdentifiers
import DMCore
import DMMarket

/// Manage Plug-ins (from the plugins tab): the installed plugins, to update, turn off and remove; pull down to
/// fetch the update sources' lists again. Plugins that are not installed only show up in a search, or
/// when the user turned on "Show Uninstalled Plug-ins" in the settings, as one list of every source (user decision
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
        model.plugins.plugins.filter { matches($0.manifest.allNames + [$0.manifest.author, $0.manifest.id]) }
    }

    /// Whether plugins that are not installed belong on the screen now.
    private var looksFurther: Bool { model.showsUninstalled || (!query.isEmpty && model.searchesUninstalled) }

    private var uninstalled: [PluginOffer] {
        guard looksFurther else { return [] }
        return model.markets.uninstalled.filter { matches($0.entry.allNames + [$0.entry.author, $0.entry.id]) }
    }

    var body: some View {
        let installed = installed, uninstalled = uninstalled, updates = model.markets.updates
        List {
            if let focus = model.markets.focus(model.marketFocus) {
                Section("Install Link on a Web Page") { MarketFocusView(focus: focus) }
            }
            if !installed.isEmpty {
                Section {
                    ForEach(installed) { plugin in
                        InstalledRow(plugin: plugin, update: updates[plugin.id]) { settingsFor = plugin }
                            .swipeActions {
                                if !plugin.builtin {
                                    // Not `role: .destructive`: the row would go before the user confirmed.
                                    Button { removing = plugin } label: { Label("Remove", systemImage: "trash") }.tint(.red)
                                }
                            }
                    }
                } header: {
                    if !uninstalled.isEmpty { Text("Installed") }
                }
            }
            if !uninstalled.isEmpty {
                Section("Not Installed") { ForEach(uninstalled) { OfferRow(offer: $0) } }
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
                        Text(BuildFlavor.current.canManageSources ? L("\"\(failure.name)\": \(failure.text)") : failure.text)
                    }
                }
            }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Plug-ins")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle("Manage Plug-ins")
        .navigationBarTitleDisplayMode(.inline)
        #if !STORE_BUILD
        .toolbar {
            if model.markets.allowsUnsigned {
                ToolbarItem(placement: .primaryAction) {
                    Button { importing = true } label: { Image(systemName: "folder.badge.plus") }
                        .accessibilityLabel("Install Plug-in from Folder or .user.js")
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
            return looksFurther ? L("No matching plug-ins") : L("No installed plug-in matches. Turn on \"Search Uninstalled Plug-ins\" in Settings to find ones you haven't installed")
        }
        guard model.showsUninstalled, noneFurther else { return nil }
        let hasSource = model.markets.sources.contains { $0.isEnabled && !$0.isUnsigned }
        return hasSource ? L("No other plug-ins to install") : L("No source is turned on. Add one or turn one on in Settings -> Sources")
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
                        Text(update.map { "\(plugin.manifest.version) \u{2192} \($0.entry.version)" } ?? plugin.manifest.version)
                            .font(.caption).foregroundStyle(.secondary)
                        if let warning = model.markets.revocationMessage(plugin) {
                            Text(warning).font(.caption).foregroundStyle(.red).lineLimit(3)
                        }
                        if plugin.namespace == OfficialSource.unsigned.id { Chip(text: L("Unsigned"), color: .orange) }
                    }
                }
                .opacity(enabled ? 1 : 0.55)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let update { OfferButton(offer: update) }
            if plugin.builtin {
                Text("Built-in").font(.caption).foregroundStyle(.secondary)
            } else {
                Toggle("Enable \"\(plugin.manifest.name)\"", isOn: Binding(get: { enabled }, set: { model.setEnabled(plugin, $0) }))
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
        content.alert("Remove \"\(plugin?.manifest.name ?? "")\"?",
                      isPresented: Binding(get: { plugin != nil }, set: { if !$0 { plugin = nil } }), presenting: plugin) { plugin in
            Button("Remove", role: .destructive) {
                onRemoved()
                model.uninstall(plugin)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its settings, logins and stored data are deleted with it. Downloaded files stay.")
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
                    importError = L("Only a plug-in folder or a .user.js file can be imported")
                    return
                }
                // A userscript: its @require / @resource are fetched once, then the user decides (install window).
                let data = try Data(contentsOf: folder)
                guard data.count <= UserscriptSideload.maxScriptBytes, let source = String(data: data, encoding: .utf8) else {
                    importError = L("This .user.js can't be read (it must be UTF-8, at most \(UserscriptSideload.maxScriptBytes >> 20) MB)")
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
            model.showBanner(L("Installed (not reviewed): \(plugin.manifest.name)"))
        } catch {
            importError = L("Installation failed: \(error.localizedDescription)")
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
                Text(entry.summary).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                if let chip = entry.releaseChip { Chip(text: chip, color: entry.release.matchesSource ? .green : .orange) }
                // Someone else's source: said, but small.
                if let source = model.markets.sources.first(where: { $0.id == offer.source.id }), !model.markets.isPreset(source) {
                    Text("From \(source.name)").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            OfferButton(offer: offer)
        }
        .padding(.vertical, 2)
    }
}

/// "Install" or "Update". Downloads and checks the plugin, then asks (`MarketInstallView`) unless an update wants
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
            .alert("Not installed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK") {}
            } message: {
                Text(failure ?? "")
            }
    }

    @ViewBuilder
    private var content: some View {
        let entry = offer.entry, installed = model.markets.installed(entry, from: offer.source)
        if !entry.isInstallable {
            Text(entry.isDelisted ? "Delisted" : "Revoked").font(.caption).foregroundStyle(.red)
        } else if !model.markets.isSupported(entry) {
            Text("Not supported by this version").font(.caption).foregroundStyle(.secondary)
        } else if working {
            ProgressView()
        } else if let installed, MarketEntry.compareVersions(entry.version, installed.manifest.version) != .orderedDescending {
            Text("Installed").font(.caption).foregroundStyle(.secondary)
        } else {
            Button(installed == nil ? "Install" : "Update", action: install).buttonStyle(.bordered)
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
                    model.showBanner(L("Updated: \(offer.entry.name) \(offer.entry.version)"))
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
/// be installed. Nothing is installed until the user taps "Install".
private struct MarketFocusView: View {
    @Environment(AppModel.self) private var model
    let focus: MarketService.Focus

    var body: some View {
        switch focus {
        case .unknownMarket(let list):
            VStack(alignment: .leading, spacing: 4) {
                if BuildFlavor.current.canManageSources {
                    Label("Source Not Added Yet", systemImage: "questionmark.circle").font(.subheadline.weight(.medium))
                    Text(list.absoluteString).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    Text("To install this, first add the source in Settings -> Sources (you'll be asked to confirm its public key), then open the link again.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Label("The App Store edition can't install this plug-in", systemImage: "questionmark.circle").font(.subheadline.weight(.medium))
                }
            }
        case .off(let source):
            Label("The source \"\(source.name)\" is turned off. Turn it on in Settings -> Sources.", systemImage: "questionmark.circle")
                .font(.callout).foregroundStyle(.secondary)
        case .loading:
            HStack { ProgressView(); Text("Reading...").foregroundStyle(.secondary) }
        case .failed(_, let error):
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.red)
        case .missing(_, let id):
            Label("Plug-in \(id) not found", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary)
        case .found(let source, let entry):
            VStack(alignment: .leading, spacing: 8) {
                OfferRow(offer: .init(entry: entry, source: source))
                if let description = entry.description, !description.isEmpty {
                    Text(description).font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Permissions").font(.caption.weight(.medium))
                    Text(Self.permissions(entry)).font(.caption).foregroundStyle(.secondary)
                }
                Text("Author: \(entry.author) - Version \(entry.version)").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private static func permissions(_ entry: MarketEntry) -> String {
        guard let permissions = try? entry.reviewedPermissions() else { return L("(can't be read)") }
        return permissions.summary
    }
}
