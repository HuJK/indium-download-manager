import ImageIO
import SwiftUI
import DMCore
import DMMarket

struct PluginsView: View {
    @Environment(AppModel.self) private var model
    @Environment(PageState.self) private var pages
    @State private var settingsFor: InstalledPlugin?
    /// The Manage Plug-ins page is open.
    @State private var managing = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.plugins.plugins) { plugin in
                    PluginRow(plugin: plugin, revoked: model.markets.revocationNote(plugin),
                              reason: model.plugins.revocationReason(plugin.id),
                              fits: !model.plugins.isIncompatible(plugin.id),
                              enabled: model.plugins.isActive(plugin.id),
                              needs: model.plugins.missingSettings(for: plugin.id) + model.accountsNeedingLogin(plugin)) {
                        model.run(plugin)
                    } onSettings: {
                        settingsFor = plugin
                    }
                }
            }
            .navigationTitle("Plug-ins")
            .sidebarButton()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    let updates = model.markets.updates.count
                    Button { managing = true } label: {
                        HStack(spacing: 5) {
                            Text("Manage")
                            if updates > 0 {
                                Text("\(updates)").font(.caption2.weight(.semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 6).padding(.vertical, 1).background(.red, in: Capsule())
                            }
                        }
                    }
                    .accessibilityLabel(updates > 0 ? "Manage Plug-ins, \(updates) updates available" : "Manage Plug-ins")
                }
            }
            .navigationDestination(isPresented: $managing) { PluginManagerView() }
            .sheet(item: $settingsFor, onDismiss: { Task { await model.refreshAllAccounts() } }) { plugin in
                PluginSettingsView(plugin: plugin)
            }
            .task { await model.refreshAllAccounts() }
            .task { await model.markets.refreshIfOld() }
            // A directory page's install link.
            .task(id: pages.marketFocus) { if pages.marketFocus != nil { managing = true } }
        }
    }
}

private struct PluginRow: View {
    let plugin: InstalledPlugin
    /// It was pulled, or its update source was removed ("Pulled", "Version Withdrawn"); it still runs.
    let revoked: String?
    /// The market's reason, shown under the summary (the chip says what happened).
    let reason: String?
    /// It works with this app (`isIncompatible`).
    let fits: Bool
    let enabled: Bool
    /// Required settings not filled in (plan section 6: the plugin "needs setting up").
    let needs: [PluginField]
    let onRun: () -> Void
    let onSettings: () -> Void

    private var runnable: Bool { plugin.manifest.mainPage != nil || plugin.manifest.screen?.browser != nil }

    var body: some View {
        HStack(spacing: 12) {
            PluginIcon(plugin: plugin)
            VStack(alignment: .leading, spacing: 3) {
                let name = Text(plugin.manifest.name).font(.body.weight(.medium))
                let version = Text(plugin.manifest.version).font(.caption).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) { name; version }
                    VStack(alignment: .leading, spacing: 1) { name.fixedSize(horizontal: false, vertical: true); version }
                }
                if let summary = plugin.manifest.summary {
                    Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                if let reason {
                    Text(reason).font(.caption).foregroundStyle(.red).lineLimit(3)
                }
                ChipRows {
                    if plugin.namespace == OfficialSource.unsigned.id { Chip(text: L("Unsigned"), color: .orange) }
                    ForEach(partLabels, id: \.self) { Chip(text: $0, color: .blue) }
                    if let revoked { Chip(text: revoked, color: .red) }
                    if !fits { Chip(text: L("Not supported by this version"), color: .red) } else if !enabled { Chip(text: L("Disabled"), color: .gray) }
                    if enabled, !needs.isEmpty {
                        Chip(text: needs.contains { $0.kind == .account } ? L("Sign-in Needed") : L("Setup Needed"), color: .orange)
                    }
                }
            }
            Spacer()
            if plugin.hasSettingsPage {
                Button(action: onSettings) { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Settings")
            }
            if runnable {
                Button("Run", action: onRun)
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
        if manifest.type == .daemon { labels.append(L("Daemon")) }
        if manifest.type == .script { labels.append(L("Attached Script")) }
        if manifest.website != nil { labels.append(L("Website")) } else if manifest.mainPage != nil { labels.append(L("Interface")) }
        if manifest.screen?.browser != nil { labels.append(L("Browser")) }
        if manifest.engine != nil { labels.append(L("Engine")) }
        if manifest.isGopeedCompat { labels.append("Gopeed") }
        if manifest.isUserscriptCompat { labels.append(L("Userscripts")) }
        return labels
    }
}

/// Chips side by side, on as many lines as they need: in some languages two of them are wider than the row.
struct ChipRows: Layout {
    private let spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let places = places(for: subviews, width: proposal.width ?? .infinity)
        return CGSize(width: places.map(\.maxX).max() ?? 0, height: places.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, place) in zip(subviews, places(for: subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + place.minX, y: bounds.minY + place.minY), proposal: ProposedViewSize(place.size))
        }
    }

    private func places(for subviews: Subviews, width: CGFloat) -> [CGRect] {
        var next = CGPoint.zero, lineHeight: CGFloat = 0
        return subviews.map { subview in
            let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            // Half a point: the width is rounded on its way here.
            if next.x > 0, next.x + size.width > width + 0.5 { next = CGPoint(x: 0, y: next.y + lineHeight + spacing); lineHeight = 0 }
            defer { next.x += size.width + spacing; lineHeight = max(lineHeight, size.height) }
            return CGRect(origin: next, size: size)
        }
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

/// An installed plugin's picture, or a symbol.
extension InstalledPlugin {
    /// Whether there is anything on its page in the settings.
    var hasSettingsPage: Bool { !builtin || manifest.settings?.isEmpty == false || manifest.screen?.browser != nil }
}

struct PluginIcon: View {
    let plugin: InstalledPlugin

    var body: some View {
        IconTile(picture: plugin.manifest.icon.flatMap { PluginPicture.of(plugin.directory.appendingPathComponent($0)) },
                 symbol: plugin.manifest.showsWebsites ? "safari" : "puzzlepiece.extension")
    }
}

/// The same for a plugin that is not installed: its list has the picture.
struct OfferIcon: View {
    @Environment(AppModel.self) private var model
    let offer: PluginOffer
    @State private var picture: PlatformImage?

    var body: some View {
        IconTile(picture: picture, symbol: "puzzlepiece.extension")
            .task(id: offer.entry.icon) { picture = await model.markets.icon(offer).flatMap(PluginPicture.of) }
    }
}

private struct IconTile: View {
    let picture: PlatformImage?
    let symbol: String

    var body: some View {
        Group {
            if let picture {
                Image(platform: picture).resizable().scaledToFit()
            } else {
                Image(systemName: symbol).font(.title2).foregroundStyle(.blue)
            }
        }
        .frame(width: 40, height: 40)
        .background(Color.raised)
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }
}

/// Plugin authors' pictures, as small as they are shown: a small file can hold a huge picture.
@MainActor
enum PluginPicture {
    private static let known = NSCache<NSString, PlatformImage>()

    static func of(_ file: URL) -> PlatformImage? {
        let changed = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        let key = "\(file.path) \(changed?.timeIntervalSince1970 ?? 0)" as NSString
        if let picture = known.object(forKey: key) { return picture }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = size[kCGImagePropertyPixelWidth] as? Int, let height = size[kCGImagePropertyPixelHeight] as? Int,
              max(width, height) <= 4096,
              let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 160] as CFDictionary) else { return nil }
        let picture = PlatformImage.of(small)
        known.setObject(picture, forKey: key)
        return picture
    }
}
