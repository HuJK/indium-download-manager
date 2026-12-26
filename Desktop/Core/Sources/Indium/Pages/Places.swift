import DMCore
import Foundation
import Observation

/// Where pages of rows are: one after another beside the lists of the main window and of the settings, in sheets over a window, and
/// in windows of their own.
@MainActor
@Observable
final class Places: PagePlaces {
    enum Window: Hashable {
        case main, settings, plugin(String)

        init(id: String) { self = id == "settings" ? .settings : id.hasPrefix("plugin/") ? .plugin(String(id.dropFirst("plugin/".count))) : .main }

        /// For Kotlin.
        var id: String {
            switch self {
            case .main: "main"
            case .settings: "settings"
            case .plugin(let id): "plugin/" + id
            }
        }
    }
    /// - `sheet`: over that window.
    /// - `window`: `isHeld`: only its own buttons close it.
    enum Place { case sheet(Window), window(isHeld: Bool) }

    @MainActor
    final class Sheet {
        fileprivate(set) var pages: [FormPage]
        let place: Place
        init(_ page: FormPage, _ place: Place) { (pages, self.place) = ([page], place) }
        var id: String { pages[0].id }
    }

    /// The pages of a sheet changed.
    fileprivate(set) var version = 0
    /// The plug-ins page of the main window, and what was opened from it.
    private(set) var plugins: [FormPage] = []
    /// The page of the settings, and what was opened from it.
    private(set) var settings: [FormPage] = []
    private(set) var sheets: [Sheet] = []
    /// The window the user did something in last: what that opens comes over it.
    @ObservationIgnored private var window = Window.main

    /// Another page after those in a list.
    func push(_ page: FormPage, on list: PageList) {
        page.begin(on: Kotlin.self)
        if list == .plugins { plugins.append(page) } else { settings.append(page) }
    }

    /// Another page after the one a page is.
    func push(_ page: FormPage, over other: String) {
        page.begin(on: Kotlin.self)
        if let sheet = sheets.first(where: { $0.pages.contains { $0.id == other } }) {
            sheet.pages.append(page)
            version += 1
        } else if plugins.contains(where: { $0.id == other }) { plugins.append(page) } else { settings.append(page) }
    }

    @discardableResult
    func open(_ page: FormPage, _ kind: PageKind) -> FormPage {
        switch kind {
        case .here: open(page, in: .sheet(window))
        case .window: open(page, in: .window(isHeld: false))
        case .front(let isHeld): open(page, in: .window(isHeld: isHeld))
        }
    }

    @discardableResult
    func open(_ page: FormPage, in place: Place) -> FormPage {
        page.begin(on: Kotlin.self)
        sheets.append(Sheet(page, place))
        return page
    }

    /// Another page of the settings' list, or none.
    func show(settings page: FormPage?) {
        let old = settings
        page?.begin(on: Kotlin.self)
        settings = page.map { [$0] } ?? []
        old.reversed().forEach { $0.end() }
    }

    /// The page goes, and those that came after it: a sheet with its first page.
    func close(_ id: String) {
        func cut(_ pages: inout [FormPage]) {
            guard let i = pages.firstIndex(where: { $0.id == id }) else { return }
            let gone = pages[i...]
            pages.removeSubrange(i...)
            gone.reversed().forEach { $0.end() }
        }
        cut(&plugins)
        cut(&settings)
        guard let i = sheets.firstIndex(where: { $0.pages.contains { $0.id == id } }) else { return }
        let sheet = sheets[i]
        if sheet.id == id { sheets.remove(at: i) } else { version += 1 }
        cut(&sheet.pages)
    }

    /// The window is gone.
    func closeAll(in window: Window) {
        for sheet in sheets { if case .sheet(window) = sheet.place { close(sheet.id) } }
        if self.window == window { self.window = .main }
    }

    private var all: [FormPage] { plugins + settings + sheets.flatMap(\.pages) }
    func page(_ id: String) -> FormPage? { all.first { $0.id == id } }

    /// To the screens, which are there now: what was opened before.
    func sendAll() { all.forEach { $0.sendAgain() } }

    /// The user does something on this page.
    func came(to id: String) {
        if settings.contains(where: { $0.id == id }) { window = .settings } else if let sheet = sheets.first(where: { $0.pages.contains { $0.id == id } }) {
            if case .sheet(let own) = sheet.place { window = own }
        } else { window = .main }
    }
    func came(to window: Window) { self.window = window }
}

/// Where they are, for Kotlin; what is in them comes by itself (`page/<number>`).
struct PlacesScreen: Encodable {
    struct Sheet: Encodable {
        var pages: [String]
        /// Nil: a window of its own.
        var window: String?
        var isHeld: Bool
    }
    var plugins, settings: [String]
    var sheets: [Sheet]

    @MainActor
    init(_ places: Places) {
        _ = places.version
        (plugins, settings) = (places.plugins.map(\.id), places.settings.map(\.id))
        sheets = places.sheets.map { sheet in
            switch sheet.place {
            case .sheet(let window): Sheet(pages: sheet.pages.map(\.id), window: window.id, isHeld: false)
            case .window(let isHeld): Sheet(pages: sheet.pages.map(\.id), window: nil, isHeld: isHeld)
            }
        }
    }
}
