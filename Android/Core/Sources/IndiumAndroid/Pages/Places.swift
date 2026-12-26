import DMCore
import Foundation
import Observation

/// Where such pages are: one after another in the tabs, and in windows over them.
@MainActor
@Observable
final class Places: PagePlaces {
    /// The pages of a window changed.
    fileprivate(set) var version = 0

    @MainActor
    final class Sheet {
        fileprivate(set) var pages: [FormPage]
        /// It covers all, and has no way out of its own (a plug-in's question).
        let isHeld: Bool
        init(_ page: FormPage, isHeld: Bool = false) { (pages, self.isHeld) = ([page], isHeld) }
        var id: String { pages[0].id }
    }

    /// The first ones are the tabs' own.
    private(set) var plugins: [FormPage] = []
    private(set) var settings: [FormPage] = []
    /// Under the new-task window, and over it.
    private(set) var sheets: [Sheet] = []
    private(set) var above: [Sheet] = []
    /// The new-task window.
    var newTask: Sheet? {
        didSet {
            oldValue?.pages.reversed().forEach { $0.end() }
            newTask?.pages.forEach { $0.begin(on: Kotlin.self) }
        }
    }

    /// The page that the tab's first one leads to, in the place of the one before: on a wide screen both are there.
    func push(_ page: FormPage, on list: PageList) {
        let before = (list == .plugins ? plugins : settings).dropFirst()
        before.first.map { close($0.id) }
        page.begin(on: Kotlin.self)
        if list == .plugins { plugins.append(page) } else { settings.append(page) }
    }

    /// Another page over the one a page is on: in its tab, or its window.
    func push(_ page: FormPage, over other: String) {
        page.begin(on: Kotlin.self)
        if let newTask, newTask.pages.contains(where: { $0.id == other }) {
            newTask.pages.append(page)
            version += 1
        } else if let i = sheets.firstIndex(where: { $0.pages.contains { $0.id == other } }) {
            sheets[i].pages.append(page)
            version += 1
        } else if let i = above.firstIndex(where: { $0.pages.contains { $0.id == other } }) {
            above[i].pages.append(page)
            version += 1
        } else if plugins.contains(where: { $0.id == other }) { plugins.append(page) } else { settings.append(page) }
    }

    @discardableResult
    func open(_ page: FormPage, _ kind: PageKind) -> FormPage {
        page.begin(on: Kotlin.self)
        switch kind {
        // Over what the user sees: whatever is open.
        case .here, .window: if newTask != nil || !above.isEmpty { above.append(Sheet(page)) } else { sheets.append(Sheet(page)) }
        case .front(let isHeld): above.append(Sheet(page, isHeld: isHeld))
        }
        return page
    }

    /// The page goes, and those that came after it: a window with its first page.
    func close(_ id: String) {
        func cut(_ pages: inout [FormPage]) {
            guard let i = pages.firstIndex(where: { $0.id == id }) else { return }
            let gone = pages[i...]
            pages.removeSubrange(i...)
            gone.reversed().forEach { $0.end() }
        }
        cut(&plugins)
        cut(&settings)
        if let newTask, newTask.pages.dropFirst().contains(where: { $0.id == id }) {
            cut(&newTask.pages)
            version += 1
        }
        for all in [\Places.sheets, \Places.above] as [ReferenceWritableKeyPath<Places, [Sheet]>] {
            for sheet in self[keyPath: all] where sheet.pages.contains(where: { $0.id == id }) {
                var pages = sheet.pages
                cut(&pages)
                if pages.isEmpty { self[keyPath: all].removeAll { $0 === sheet } } else {
                    sheet.pages = pages
                    version += 1
                }
            }
        }
    }

    func page(_ id: String) -> FormPage? { (plugins + settings + (sheets + above + (newTask.map { [$0] } ?? [])).flatMap(\.pages)).first { $0.id == id } }
}

/// Where they are, for Kotlin; what is in them comes by itself (`page/<number>`).
struct PlacesScreen: Encodable {
    struct Window: Encodable {
        var pages: [String]
        var isHeld: Bool
    }
    var plugins, settings: [String]
    var sheets, above: [Window]
    var newTask: Window?

    @MainActor
    init(_ places: Places) {
        _ = places.version
        (plugins, settings) = (places.plugins.map(\.id), places.settings.map(\.id))
        newTask = places.newTask.map { Window(pages: $0.pages.map(\.id), isHeld: false) }
        sheets = places.sheets.map { Window(pages: $0.pages.map(\.id), isHeld: $0.isHeld) }
        above = places.above.map { Window(pages: $0.pages.map(\.id), isHeld: $0.isHeld) }
    }
}
