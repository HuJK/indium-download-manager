import DMCore
import DMWeb
import Foundation

// Rows: the pages that are made of rows, and the order in which films play, for the programs whose screens Kotlin draws (Android/, Desktop/).
// What is on a page and what it does is here, in the order and the words of the iPhone's and the Mac's (App/UI). Apple's apps have their
// own screens and leave this folder out.
//
// Where a phone and a computer are not the same, the program answers: its `Bridge` is the `RowsProgram`, its `Places` are the `PagePlaces`,
// and what shows its films is the `FilmScreen` (FilePlayer.swift).

/// The program around the pages.
@MainActor
protocol RowsProgram: AnyObject {
    associatedtype OwnPlaces: PagePlaces
    var model: AppModel { get }
    var places: OwnPlaces { get }
    /// What the plug-ins page and the settings were opened for, and what is unfinished there.
    var pageState: PageState { get }
    /// Of all the windows in which something may be asked.
    var overlays: [Overlay] { get }

    /// What the screens get a page's view by. Nil: it has none.
    func viewID(of page: any BrowserPage) -> String?
    func closeNewTask(_ page: NewTaskPage)

    // MARK: What the system does

    /// What the user picks in the system's window; nil: nothing. It throws where that cannot be used.
    func pick(_ what: Picked) async throws -> URL?
    /// `Picked.contents` and `.file` have been read.
    func release(_ picked: URL)
    /// - Parameter page: the web page it is about, where windows are many.
    /// - Returns: what the button stands for; false: it was closed without one.
    func ask(_ message: String, title: String?, buttons: [(String, Bool)], over page: (any BrowserPage)?) async -> Bool
    /// A task needs the user, who may be elsewhere. True: this is enough; else a banner says it, too.
    func remind(_ task: UUID, title: String, text: String) -> Bool
    /// The user knows, or it is over.
    func forgetReminder(of task: UUID)

    // MARK: What it shows in a way of its own

    /// What the app's own space for downloads is called.
    var rootName: String { get }
    /// "Save In", and how another folder is chosen from there.
    /// - Parameter page: the one that has the row.
    func saveRow(_ spot: SaveSpot, on page: FormPage, failed: @escaping (String) -> Void, _ chosen: @escaping (SaveSpot) -> Void) -> Row
    /// Copies or shares something a task has.
    func linkRow(_ title: String, _ link: String) -> Row
    /// The day and the time, as the user writes them.
    func text(of date: Date) -> String
    /// What the screens draw a log by (`Form.log`): a plug-in's, or without one the app's.
    func log(of plugin: String?) -> JSONValue
}

enum Picked {
    /// To work in from now on, by its path.
    case folder
    /// A folder of which all is read at once, and not again: it may be a copy.
    case contents
    /// A file with one of these endings, to be read at once.
    case file([String])
}

/// The lists that pages open beside.
enum PageList { case plugins, settings }

enum PageKind {
    /// Over what the user is in, who asked for it.
    case here
    /// The same, and where windows are many the user can go on with the rest meanwhile.
    case window
    /// Nobody asked for it: over everything. `isHeld`: only its own buttons close it.
    case front(isHeld: Bool)
}

/// Where the pages are: one after another beside the lists, and in windows. It opens and ends them (`FormPage.begin`, `end`).
@MainActor
protocol PagePlaces: AnyObject {
    /// What one of a list's rows leads to.
    func push(_ page: FormPage, on list: PageList)
    /// After the page of that name, where that is.
    func push(_ page: FormPage, over other: String)
    @discardableResult func open(_ page: FormPage, _ kind: PageKind) -> FormPage
    /// The page goes, and those that came after it: a window with its first page.
    func close(_ id: String)
}
