import DMCore
import Foundation

// Pages that are made of rows, as nearly all of the settings are: they are written here, in the order and the words of the Mac's
// (App/UI), and Kotlin draws any of them (ui/Form.kt). What the user does comes back with the name of the row.
// All of Pages/ began as a copy of Android's (Android/Core/Sources/IndiumAndroid/Pages); both should become one.

/// What a page shows now.
@MainActor
struct Form {
    var title: String
    /// Instead of "Back" or "Close".
    var leading: Action?
    /// At the end of the bar: with a symbol a round button; several under one with `menu`.
    var bar: [Action] = []
    /// A field above the rows, to look for something.
    var search: Row?
    /// One of several, above the rows.
    var segments: Row?
    /// Nothing to show: a symbol, a title, a remark.
    var empty: (symbol: String, title: String, detail: String?)?
    var web: WebPart?
    /// Drawn by a page of Kotlin's own: a log (a plug-in's, or "" for the app's), a long text in a file.
    var log, file: String?
    /// Things under one another, without the frames of a form.
    var isList = false
    var groups: [Group] = []

    init(_ title: String, leading: Action? = nil, bar: [Action] = [], @Rows<Group> _ groups: () -> [Group] = { [] }) {
        (self.title, self.leading, self.bar, self.groups) = (title, leading, bar, groups())
    }
}

/// A web page that fills the rest, under a bar that says where it is.
struct WebPart {
    /// What the screens get its view by (`BrowserPage.viewID`).
    var page: String?
    /// Nil: no bar.
    var host: String?
    var isSecure = false, isLoading = false
    var progress = 0.0
    var action: Action?
    /// Above it.
    var note, detail: String?
}

@MainActor
struct Group {
    var title, note: String?
    /// The remark says that something is wrong.
    var isBad = false
    var rows: [Row]
    /// The rows that can be moved, by their places in the group, and what does it.
    var moves: (count: Int, run: (Int, Int) -> Void)?

    init(_ title: String? = nil, note: String? = nil, isBad: Bool = false, @Rows<Row> _ rows: () -> [Row]) { (self.title, self.note, self.isBad, self.rows) = (title, note, isBad, rows()) }
}

/// Something to press. `confirm`: only after the user said so. `ask`: with a text, which the user gives.
@MainActor
struct Action {
    struct Confirm {
        var title: String
        var message: String?
        var button: String
    }
    struct Ask { var title: String, message: String? = nil, value = "", hint = "", button: String, isSecret = false }
    var title: String
    var symbol: String?
    var isDangerous = false, isEnabled = true, isBold = false
    var detail: String?
    var confirm: Confirm?
    var ask: Ask?
    /// It comes with what is on the clipboard.
    var pastes = false
    /// It opens these.
    var menu: [Action] = []
    var run: (JSONValue) -> Void = { _ in }

    init(_ title: String, _ symbol: String? = nil, isDangerous: Bool = false, isEnabled: Bool = true, isBold: Bool = false, detail: String? = nil, confirm: Confirm? = nil, _ run: @escaping () -> Void) {
        (self.title, self.symbol, self.isDangerous, self.isEnabled, self.isBold, self.detail, self.confirm) = (title, symbol, isDangerous, isEnabled, isBold, detail, confirm)
        self.run = { _ in run() }
    }
    init(_ title: String, _ symbol: String? = nil, ask: Ask, _ run: @escaping (String) -> Void) {
        (self.title, self.symbol, self.ask) = (title, symbol, ask)
        self.run = { run($0.stringValue ?? "") }
    }
    /// The system's window comes first, to pick a folder, or a file with one of these endings.
    init(_ title: String, _ symbol: String? = nil, picks endings: [String]?, _ chosen: @escaping (URL) -> Void) {
        (self.title, self.symbol) = (title, symbol)
        run = { _ in Task { if let url = await Bridge.shared.platform.pick(endings).first { chosen(url) } } }
    }
    /// Between others in a menu.
    static let line = Action("") {}
    init(_ title: String, _ symbol: String? = nil, menu: [Action]) { (self.title, self.symbol, self.menu) = (title, symbol, menu) }
}

@MainActor
struct Row {
    enum Kind: String { case fact, note, link, toggle, pick, button, field, card, action, menu }
    struct Choice {
        var id: String?
        var title: String
    }
    struct Chip { var text, color: String; var symbol: String? }

    var kind: Kind
    /// What it is known by while its page changes; else its title is.
    var key: String? = nil
    var title: String
    var value: String? = nil
    var detail: String? = nil
    /// Below the detail, small.
    var more: [String] = []
    var symbol: String? = nil
    var color: String? = nil
    /// A picture's file, instead of the symbol.
    var picture: String? = nil
    /// Words after the title, small.
    var aside: String? = nil
    /// A switch at its end.
    var `switch`: (title: String, isOn: Bool, run: (Bool) -> Void)? = nil
    /// It is off: all of it is pale.
    var isPale = false
    /// Something is on its way.
    var isBusy = false
    var isOn = false, isEnabled = true, isDangerous = false, isSecret = false, isCode = false
    var choices: [Choice] = []
    var hint = "", keyboard = "text"
    var lines = 1
    var chips: [Chip] = []
    /// 0...1.
    var fraction: Double? = nil
    var confirm: Action.Confirm? = nil
    /// Buttons in it, at its end.
    var buttons: [Action] = []
    /// What a long press opens; those with `swipes` are at its end, too.
    var menu: [Action] = []
    var swipes: [Action] = []
    var run: ((JSONValue) -> Void)? = nil

    private init(_ kind: Kind, _ title: String) { (self.kind, self.title) = (kind, title) }

    static func fact(_ title: String, _ value: String, color: String? = nil) -> Row { make(.fact, title) { ($0.value, $0.color) = (value, color) } }
    static func note(_ text: String, color: String? = nil) -> Row { make(.note, text) { $0.color = color } }
    static func link(_ title: String, value: String? = nil, symbol: String? = nil, detail: String? = nil, isEnabled: Bool = true, _ run: @escaping () -> Void) -> Row {
        make(.link, title) {
            ($0.value, $0.symbol, $0.detail, $0.isEnabled) = (value, symbol, detail, isEnabled)
            $0.run = { _ in run() }
        }
    }
    static func toggle(_ title: String, _ isOn: Bool, detail: String? = nil, isEnabled: Bool = true, _ run: @escaping (Bool) -> Void) -> Row {
        make(.toggle, title) {
            ($0.isOn, $0.detail, $0.isEnabled) = (isOn, detail, isEnabled)
            $0.run = { run($0.boolValue ?? false) }
        }
    }
    static func pick(_ title: String, _ choices: [Choice], _ chosen: String?, detail: String? = nil, isEnabled: Bool = true, _ run: @escaping (String?) -> Void) -> Row {
        make(.pick, title) {
            ($0.choices, $0.value, $0.detail, $0.isEnabled) = (choices, chosen, detail, isEnabled)
            $0.run = { run($0.stringValue) }
        }
    }
    /// The same for values of any kind.
    static func pick<T: Hashable>(_ title: String, _ all: [(T, String)], _ chosen: T, detail: String? = nil, isEnabled: Bool = true, _ run: @escaping (T) -> Void) -> Row {
        pick(title, all.enumerated().map { Choice(id: "\($0.offset)", title: $0.element.1) }, all.firstIndex { $0.0 == chosen }.map { "\($0)" }, detail: detail, isEnabled: isEnabled) {
            if let index = $0.flatMap({ Int($0) }), all.indices.contains(index) { run(all[index].0) }
        }
    }
    static func button(_ title: String, _ symbol: String? = nil, isDangerous: Bool = false, isEnabled: Bool = true, confirm: Action.Confirm? = nil, _ run: @escaping () -> Void) -> Row {
        make(.button, title) {
            ($0.symbol, $0.isDangerous, $0.isEnabled, $0.confirm) = (symbol, isDangerous, isEnabled, confirm)
            $0.run = { _ in run() }
        }
    }
    /// What is chosen, and a menu to choose something else.
    static func menu(_ title: String, _ value: String, _ menu: [Action]) -> Row { make(.menu, title) { ($0.value, $0.menu) = (value, menu) } }
    /// A button that asks for something first.
    static func action(_ action: Action) -> Row { make(.action, action.title) { $0.buttons = [action] } }
    static func field(_ title: String?, _ value: String, hint: String = "", key: String? = nil, lines: Int = 1, keyboard: String = "text", isSecret: Bool = false, isCode: Bool = false, isEnabled: Bool = true,
                      buttons: [Action] = [], _ run: @escaping (String) -> Void) -> Row {
        make(.field, title ?? "") {
            ($0.value, $0.hint, $0.lines, $0.keyboard) = (value, hint, lines, keyboard)
            ($0.isSecret, $0.isCode, $0.isEnabled, $0.key, $0.buttons) = (isSecret, isCode, isEnabled, key ?? title ?? "field", buttons)
            $0.run = { run($0.stringValue ?? "") }
        }
    }
    /// A thing with a picture, words about it, and what can be done with it.
    static func card(_ title: String, key: String? = nil, symbol: String? = nil, color: String? = nil, detail: String? = nil, more: [String] = [], chips: [Chip] = [], buttons: [Action] = [], menu: [Action] = [],
                     swipes: [Action] = [], _ run: (() -> Void)? = nil) -> Row {
        make(.card, title) {
            ($0.key, $0.symbol, $0.color, $0.detail, $0.more, $0.chips) = (key, symbol, color, detail, more, chips)
            ($0.buttons, $0.menu, $0.swipes) = (buttons, menu, swipes)
            if let run { $0.run = { _ in run() } }
        }
    }

    private static func make(_ kind: Kind, _ title: String, _ change: (inout Row) -> Void) -> Row {
        var row = Row(kind, title)
        change(&row)
        return row
    }

    /// It can be deleted: swiped, or with a long press.
    func deletes(_ title: String, _ symbol: String = "trash", asks confirm: Action.Confirm, _ run: @escaping () -> Void) -> Row {
        with {
            let action = Action(title, symbol, isDangerous: true, confirm: confirm, run)
            $0.swipes.append(action)
            $0.menu.append(action)
        }
    }

    func with(_ change: (inout Row) -> Void) -> Row {
        var row = self
        change(&row)
        return row
    }
}

@resultBuilder
enum Rows<Part> {
    static func buildExpression(_ part: Part) -> [Part] { [part] }
    static func buildExpression(_ part: Part?) -> [Part] { part.map { [$0] } ?? [] }
    static func buildExpression(_ parts: [Part]) -> [Part] { parts }
    static func buildBlock(_ parts: [Part]...) -> [Part] { parts.flatMap { $0 } }
    static func buildOptional(_ parts: [Part]?) -> [Part] { parts ?? [] }
    static func buildEither(first: [Part]) -> [Part] { first }
    static func buildEither(second: [Part]) -> [Part] { second }
    static func buildArray(_ parts: [[Part]]) -> [Part] { parts.flatMap { $0 } }
}

// MARK: To Kotlin

private extension JSONValue {
    var intValue: Int? { numberValue.flatMap { Int(exactly: $0) } }
}

/// Writes a form down, and keeps what each of its names does.
@MainActor
struct FormWriter {
    private(set) var actions: [String: (JSONValue) -> Void] = [:]

    private mutating func name(_ wanted: String, _ run: @escaping (JSONValue) -> Void) -> JSONValue {
        var name = wanted, count = 2
        while actions[name] != nil {
            name = "\(wanted)#\(count)"
            count += 1
        }
        actions[name] = run
        return .string(name)
    }

    private func text(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }

    mutating func write(_ form: Form) -> JSONValue {
        var out: [String: JSONValue] = ["title": .string(form.title), "bar": .array(form.bar.map { write($0, "bar") })]
        if let leading = form.leading { out["leading"] = write(leading, "leading") }
        if let search = form.search { out["search"] = write(search, "search") }
        if let segments = form.segments { out["segments"] = write(segments, "segments") }
        if let empty = form.empty { out["empty"] = .object(["symbol": .string(empty.symbol), "title": .string(empty.title), "detail": text(empty.detail)]) }
        if let web = form.web {
            out["web"] = .object(["page": text(web.page), "host": text(web.host), "secure": .bool(web.isSecure), "loading": .bool(web.isLoading), "progress": .number(web.progress),
                                  "action": web.action.map { write($0, "web") } ?? .null, "note": text(web.note), "detail": text(web.detail)])
        }
        if form.isList { out["list"] = .bool(true) }
        if let log = form.log { out["log"] = lines(log.isEmpty ? nil : log) }
        if let file = form.file { out["file"] = .string(file) }
        out["groups"] = write(form.groups)
        return .object(out)
    }

    mutating func write(_ groups: [Group]) -> JSONValue {
        .array(groups.filter { !$0.rows.isEmpty || $0.note != nil }.enumerated().map { index, group in
            var out: [String: JSONValue] = ["title": text(group.title), "note": text(group.note), "bad": .bool(group.isBad), "rows": .array(group.rows.map { write($0, group.title ?? "\(index)") })]
            if let moves = group.moves, moves.count > 1 {
                out["movable"] = .number(Double(moves.count))
                out["move"] = name("\(index)/move") { if let from = $0["from"]?.intValue, let to = $0["to"]?.intValue { moves.run(from, to) } }
            }
            return .object(out)
        })
    }

    private mutating func write(_ row: Row, _ group: String) -> JSONValue {
        let own = group + "/" + (row.key ?? row.title)
        var out: [String: JSONValue] = ["kind": .string(row.kind.rawValue), "key": .string(own), "title": .string(row.title)]
        if let run = row.run { out["act"] = name(own, run) }
        if let value = row.value { out["value"] = .string(value) }
        if let detail = row.detail { out["detail"] = .string(detail) }
        if !row.more.isEmpty { out["more"] = .array(row.more.map(JSONValue.string)) }
        if let symbol = row.symbol { out["symbol"] = .string(symbol) }
        if let color = row.color { out["color"] = .string(color) }
        if let picture = row.picture { out["picture"] = .string(picture) }
        if let aside = row.aside { out["aside"] = .string(aside) }
        if row.isPale { out["pale"] = .bool(true) }
        if row.isBusy { out["busy"] = .bool(true) }
        if let it = row.switch { out["switch"] = .object(["title": .string(it.title), "on": .bool(it.isOn), "act": name(own + "/switch") { it.run($0.boolValue ?? false) }]) }
        for (key, value) in ["on": row.isOn, "disabled": !row.isEnabled, "dangerous": row.isDangerous, "secret": row.isSecret, "code": row.isCode] where value { out[key] = .bool(true) }
        if row.kind == .pick { out["choices"] = .array(row.choices.map { .object(["id": text($0.id), "title": .string($0.title)]) }) }
        if row.kind == .field { (out["hint"], out["keyboard"], out["lines"]) = (.string(row.hint), .string(row.keyboard), .number(Double(row.lines))) }
        if !row.chips.isEmpty { out["chips"] = .array(row.chips.map { .object(["text": .string($0.text), "color": .string($0.color), "symbol": text($0.symbol)]) }) }
        if let fraction = row.fraction { out["fraction"] = .number(fraction) }
        if let confirm = row.confirm { out["confirm"] = write(confirm) }
        for (key, all) in ["buttons": row.buttons, "menu": row.menu, "swipes": row.swipes] where !all.isEmpty { out[key] = .array(all.map { write($0, own + "/" + key) }) }
        return .object(out)
    }

    /// Of a plug-in's log, or the app's own; the newest first.
    private func lines(_ plugin: String?) -> JSONValue {
        .array((plugin.map(Bridge.shared.model.plugins.logLines) ?? Bridge.shared.model.log.lines).reversed().map {
            .object(["time": .string($0.time.shown(.omitted, .standard)), "by": .string($0.by == .app ? L("App") : L("Plug-in")), "bad": .bool($0.level == .error), "text": .string($0.text)])
        })
    }

    private func write(_ confirm: Action.Confirm) -> JSONValue { .object(["title": .string(confirm.title), "message": text(confirm.message), "button": .string(confirm.button)]) }

    private mutating func write(_ action: Action, _ place: String) -> JSONValue {
        let own = place + "/" + action.title
        var out: [String: JSONValue] = ["title": .string(action.title), "symbol": text(action.symbol), "detail": text(action.detail)]
        for (key, value) in ["disabled": !action.isEnabled, "dangerous": action.isDangerous, "bold": action.isBold, "paste": action.pastes] where value { out[key] = .bool(true) }
        if let confirm = action.confirm { out["confirm"] = write(confirm) }
        if let ask = action.ask {
            out["ask"] = .object(["title": .string(ask.title), "message": text(ask.message), "value": .string(ask.value), "hint": .string(ask.hint), "button": .string(ask.button), "secret": .bool(ask.isSecret)])
        }
        if action.menu.isEmpty { out["act"] = name(own, action.run) } else { out["menu"] = .array(action.menu.map { write($0, own) }) }
        return .object(out)
    }
}
