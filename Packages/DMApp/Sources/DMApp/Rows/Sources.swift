import DMCore
import DMMarket
import Foundation
import Observation

/// Where plug-ins come from (App/UI/SourcesView.swift).
@MainActor
extension RowsProgram {
    func sourcesPage() -> FormPage {
        Task { await model.markets.refresh() }
        var page: FormPage!
        page = FormPage { [unowned self] in
            let sources = model.markets.sources
            var list = Group(note: L("For plug-ins of the same name, the source higher in the list is used.")) {
                sources.map { source in
                    Row.card(source.name, key: source.id, detail: source.indexURL?.absoluteString ?? L("From a folder or .user.js; not reviewed")) { self.openSource(source.id, after: page.id) }.with {
                        $0.isPale = !source.isEnabled
                        if source.isEnabled, let error = model.markets.errors[source.id] { $0.more = [error] }
                        $0.switch = (L("Enable \"\(source.name)\""), source.isEnabled, { self.model.markets.setEnabled(source, $0) })
                    }.deletes(L("Delete"), asks: removal(of: source)) { self.model.markets.remove(source) }
                }
                if sources.isEmpty { Row.note(L("There are no sources, so plug-ins can't be installed or updated. Tap + at the top right to add one.")) }
            }
            list.moves = (sources.count, { from, to in
                var ids = sources.map(\.id)
                ids.shift(from, to)
                self.model.markets.reorder(ids)
            })
            return Form(L("Sources"), bar: [Action(L("Add Source"), "plus") { self.pageState.addingSource = AddSourceRequest() }]) { list }.with { $0.isList = true }
        }
        return page
    }

    private func removal(of source: UpdateSource) -> Action.Confirm {
        let count = model.plugins.plugins.filter { $0.namespace == source.id }.count
        return .init(title: L("Delete \"\(source.name)\"?"), message: count == 0 ? L("You can add it back later.")
            : L("\(count: count) plug-ins installed from it become \"Delisted\": they still work but can't be installed again or updated. Adding the source back restores them."), button: L("Delete"))
    }

    private func openSource(_ id: String, after sources: String) {
        var page: FormPage!
        page = FormPage { [unowned self] in
            guard let source = model.markets.sources.first(where: { $0.id == id }) else { return Form("") }
            let index = model.markets.indexes[id], installed = model.plugins.plugins.filter { $0.namespace == id }, error = model.markets.errors[id]
            return Form(source.name) {
                Group(note: source.isUnsigned ? L("Nobody has reviewed these plug-ins; install only what you trust.") : error, isBad: !source.isUnsigned) {
                    Row.toggle(L("Enabled"), source.isEnabled) { self.model.markets.setEnabled(source, $0) }
                    if let url = source.indexURL {
                        Row.card(L("Address"), detail: url.absoluteString)
                        Row.card(L("Public Key Fingerprint"), detail: source.market?.keyFingerprint ?? L("Invalid")).with { $0.isCode = true }
                    }
                    if let index {
                        Row.fact(L("Plug-ins"), "\(index.installablePlugins.count)")
                        Row.fact(L("List Updated"), text(of: index.generatedAt))
                    }
                }
                Group(L("Plug-ins Installed from Here")) { installed.map { Row.fact($0.manifest.name, $0.manifest.version) } }
                Group { Row.button(L("Delete Source"), isDangerous: true, confirm: removal(of: source)) {
                    self.places.close(page.id)
                    self.model.markets.remove(source)
                } }
            }
        }
        places.push(page, over: sources)
    }

    func pageToAdd(_ request: AddSourceRequest) -> FormPage {
        let state = SourceSearch(model)
        let page = FormPage(gone: { [pageState] in if pageState.addingSource?.id == request.id { pageState.addingSource = nil } }) { state.form }
        state.close = { [places] in places.close(page.id) }
        if !request.text.isEmpty { state.begin(SourceAddress(request.text)?.text ?? request.text) }
        return page
    }
}

/// One line to paste. The app looks what is there and checks the signature; the user compares the key's fingerprint and adds it.
@MainActor
@Observable
private final class SourceSearch {
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored var close: () -> Void = {}
    private var text = ""
    private var key = ""
    private var needsKey = false
    private var looking = false
    private var found: [(source: UpdateSource, plugins: Int)] = []
    private var failure: String?

    init(_ model: AppModel) { self.model = model }

    var form: Form {
        Form(L("Add Source"), leading: Action(L("Close")) { self.close() }) {
            Group(L("Default Sources")) { model.markets.missingPresets.map { preset in Row.card(preset.name, key: preset.id, buttons: [Action(L("Add Back")) { self.add(preset) }]) } }
            Group(L("Address"), note: failure ?? L("Paste the address of a plug-in directory, or of its list (.json)."), isBad: failure != nil) {
                Row.field(nil, text, hint: "https://...", key: "address", lines: 0, keyboard: "url") {
                    (self.text, self.found, self.needsKey, self.failure) = ($0, [], false, nil)
                }
                if needsKey { Row.field(nil, key, hint: L("Public Key (base64)"), key: "key", lines: 0, isCode: true) { self.key = $0 } }
                if looking { Row.note(L("Reading...")) } else { Row.button(L("Find"), isEnabled: address != nil) { self.look() } }
            }
            found.map { item in
                Group(note: L("Compare this with the fingerprint its operator publishes. Plug-ins are reviewed by the operator of this source, not by Indium.")) {
                    Row.fact(L("Name"), item.source.name)
                    Row.fact(L("Plug-ins"), "\(item.plugins)")
                    Row.card(L("Public Key Fingerprint"), detail: item.source.market?.keyFingerprint ?? L("Invalid")).with { $0.isCode = true }
                    Row.button(L("Add This Source")) { self.add(item.source) }
                }
            }
        }
    }

    func begin(_ text: String) {
        self.text = text
        look()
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
        (looking, failure) = (true, nil)
        Task {
            do { found = try await model.markets.find(address) } catch {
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
                    close()
                }
            } catch { failure = error.localizedDescription }
        }
    }
}
