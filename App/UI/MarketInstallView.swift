import SwiftUI
import DMCore
import DMMarket

/// Before a market's plugin is installed: what it may do. The market's review is the limit
/// (`PluginManifest.limit`), so this is what the plugin really gets. An update asks only when it may do
/// more than the version installed. Whoever shows it discards `prepared` once it is closed.
struct MarketInstallView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let prepared: MarketService.Prepared

    private var manifest: PluginManifest { prepared.manifest }
    private var isUpdate: Bool { prepared.additions != nil }

    var body: some View {
        NavigationStack {
            GroupedForm {
                Section {
                    LabeledContent("Name", value: manifest.name)
                    LabeledContent("Version", value: manifest.version)
                    LabeledContent("Author", value: prepared.entry.author)
                    #if !STORE_BUILD
                    LabeledContent("Source", value: prepared.source.name)
                    #endif
                }
                Section {
                    ReleaseRows(release: prepared.release)
                    if let url = URL(string: prepared.entry.source.repo) {
                        Link(prepared.release.closedSource ? "From the Author" : "Source Code", destination: url)
                    }
                } header: {
                    Text("Origin")
                } footer: {
                    if prepared.isWeaker {
                        Text("The version you have comes from public source code; nobody has checked this one.").foregroundStyle(.orange)
                    } else {
                        Text(prepared.release.explanation)
                    }
                }
                if let additions = prepared.additions, !additions.isEmpty {
                    Section {
                        ForEach(additions, id: \.self) { Text(Self.readable($0)) }
                    } header: {
                        Text("More Permissions in This Version")
                    }
                }
                Section {
                    Text(manifest.type == .script ? manifest.allPermissions.scriptSummary : manifest.allPermissions.summary)
                } header: {
                    Text(isUpdate ? "All Permissions After the Update" : "What It Can Do")
                }
            }
            .windowTitle(isUpdate ? "Update Plug-in" : "Install Plug-in")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(isUpdate ? "Update" : "Install") { install() } }
            }
        }
        // All of it at once: where it comes from and what it may do are what the user agrees to.
        .presentationDetents([.large])
    }

    private func install() {
        do {
            try model.markets.finish(prepared)
            model.showBanner(isUpdate ? L("Updated: \(manifest.name)") : L("Installed: \(manifest.name)"))
        } catch {
            model.showBanner(L("Installation failed: \(error.marketText)"))
        }
        dismiss()
    }

    /// `AreaPermissions.beyond` names permissions as the manifest writes them.
    private static func readable(_ line: String) -> String {
        let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let value = parts.count > 1 ? parts[1].replacingOccurrences(of: ", ", with: L(", ")) : ""
        let hosts = value == "*" ? L("any site") : value
        switch parts.first {
        case "network": return L("Connect to: \(hosts)")
        case "cookies": return value == "read" ? L("Read logins") : L("Use logins (attached by the app)")
        case "cookiesAdjustable": return L("Management of logins can be turned off in settings")
        case "web": return L("Browse web pages")
        case "web.navigate": return L("Open sites: \(hosts)")
        case "web.script": return value == "page" ? L("Run code in the page's own context") : L("Run code in pages")
        case "web.sniff": return L("Detect media")
        case "web.openApps": return L("Open other apps")
        case "web.hiddenOnly": return L("Open visible pages")
        case "sockets": return L("Sockets: \(value)")
        case "tasks": return L("Add download tasks")
        case "engines": return L("Hand over to other engines: \(value)")
        case "storage": return L("Store data")
        default: return line
        }
    }
}

/// How the store came by a plugin and who signed it, before installing and on the plugin's page.
struct ReleaseRows: View {
    let release: InstalledRelease

    var body: some View {
        LabeledContent("Package", value: release.label)
        if release.closedSource { LabeledContent("Source Code", value: L("Not public")) }
        LabeledContent("Author Signature") {
            Text(release.authorFingerprint).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
    }
}

extension InstalledRelease {
    var label: String {
        if origin == .build { return L("Built from source") }
        if closedSource { return L("Provided by the author") }
        return matchesSource ? L("Provided by the author, checked against the source code") : L("Provided by the author, not checked against the source code")
    }

    var explanation: String {
        if origin == .build { return L("Built again from the public source code; it's the same file the author signed.") }
        if closedSource { return L("Built by the author without publishing the source code, so nobody else can check what it does.") }
        if let verifiedBy, matchesSource { return L("Built by the author; \(verifiedBy) built it again from the source code and got the same file.") }
        return L("Built by the author; nobody has checked that it matches the source code.")
    }
}

extension MarketEntry {
    /// For the list: only what is less than "built from source" needs saying.
    var releaseChip: String? {
        guard release.origin == .prebuilt else { return nil }
        if release.closedSource { return L("Source not public") }
        return release.matchesSource ? L("Source checked") : L("Source not checked")
    }
}
