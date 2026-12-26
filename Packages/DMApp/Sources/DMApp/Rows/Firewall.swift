import DMCore
import Foundation
import Observation

extension FirewallRules {
    /// "Unrestricted", or how many rules there are.
    var summary: String { isEmpty ? L("Unrestricted") : L("\(count: packets.count + names.count) rules") }
}

/// A rule while it is written.
@MainActor
@Observable
final class RuleDraft<Rule> {
    var rule: Rule
    var text: String
    init(_ rule: Rule, _ text: String) { (self.rule, self.text) = (rule, text) }
}

/// One firewall's rules: the app's, a plug-in's or a task's, all in the same form (App/UI/FirewallView.swift).
@MainActor
final class FirewallPages {
    enum Owner {
        /// The App Store build's fixed rule is shown first and cannot be changed.
        case app
        /// What the plug-in declared follows the user's rules, read-only; the rest is refused.
        case plugin(declared: FirewallRules, name: String, pages: Bool)
        /// Of a task about to be made.
        case task
    }

    private let program: any RowsProgram
    private let owner: Owner
    private let get: () -> FirewallRules
    private let set: (FirewallRules) -> Void

    init(_ program: any RowsProgram, _ owner: Owner, get: @escaping () -> FirewallRules, set: @escaping (FirewallRules) -> Void) { (self.program, self.owner, self.get, self.set) = (program, owner, get, set) }

    private var rules: FirewallRules { get { get() } set { set(newValue) } }

    var page: FormPage { FormPage { self.form } }

    private var form: Form {
        let fixed: [FirewallRules.Packet], declared: FirewallRules, remark: String?
        switch owner {
        case .app: (fixed, declared, remark) = (BuildFlavor.current.fixedFirewallRules, FirewallRules(), nil)
        case .plugin(let own, let name, let pages):
            (fixed, declared) = ([], own)
            remark = [own.isEmpty ? nil : L("Rules with a lock are declared by \"\(name)\"."),
                      pages ? L("Pages in its browser follow only your rules; if nothing matches, they are allowed.") : nil].compactMap { $0 }.joined(separator: "\n")
        case .task: (fixed, declared, remark) = ([], FirewallRules(), L("The app's own firewall has to allow the connection too."))
        }
        let packets = rules.packets, names = rules.names
        var l3 = Group(L("L3 Firewall"), note: L("Checks the resolved IP address and the port.")) {
            packets.map { rule in row(rule).with { $0.run = { _ in self.edit(rule) } }.deletes(L("Delete"), asks: confirm(rule.endpoints.map(\.description))) { self.rules.packets.removeAll { $0.id == rule.id } } }
            fixed.map { locked(row($0), L("Fixed rule")) }
            declared.packets.map { locked(row($0), L("Declared by the plug-in")) }
            Row.button(L("Add L3 Rule")) { self.edit(FirewallRules.Packet(endpoints: [])) }
        }
        l3.moves = (packets.count, { from, to in self.rules.packets.shift(from, to) })
        var l4 = Group(L("L4 Firewall"), note: L("Checks the domain. The first match from the top applies. If either L3 or L4 blocks, the connection is blocked. If nothing matches: \(declared.fallback == .drop ? L("Block") : L("Allow")).")) {
            names.map { rule in row(rule).with { $0.run = { _ in self.edit(rule) } }.deletes(L("Delete"), asks: confirm(rule.hosts.map(\.description))) { self.rules.names.removeAll { $0.id == rule.id } } }
            declared.names.map { locked(row($0), L("Declared by the plug-in")) }
            Row.button(L("Add L4 Rule")) { self.edit(FirewallRules.Name(hosts: [])) }
        }
        l4.moves = (names.count, { from, to in self.rules.names.shift(from, to) })
        return Form(L("Firewall||settings")) {
            l3
            l4
            remark.flatMap { $0.isEmpty ? nil : Group(note: $0) {} }
        }
    }

    private func confirm(_ words: [String]) -> Action.Confirm { .init(title: L("Delete \"\(words.joined(separator: ", "))\"?"), message: nil, button: L("Delete")) }

    private func locked(_ row: Row, _ why: String) -> Row { row.with { ($0.key, $0.symbol, $0.color) = ("fixed/" + ($0.key ?? ""), "lock.fill", "gray") } }

    private func chip(_ action: FirewallRules.Action) -> Row.Chip { .init(text: action == .drop ? "DROP" : "ALLOW", color: action == .drop ? "red" : "green") }

    private func row(_ rule: FirewallRules.Packet) -> Row {
        let way = [rule.direction == .outbound ? L("Outbound") : L("Inbound"), rule.transport == .any ? nil : rule.transport.rawValue.uppercased()].compactMap { $0 }.joined(separator: " ")
        return Row.card(way, key: "\(rule.id)", detail: rule.endpoints.map(\.description).joined(separator: "\n"), chips: [chip(rule.action)]).with { $0.isCode = true }
    }

    private func row(_ rule: FirewallRules.Name) -> Row {
        Row.card("", key: "\(rule.id)", detail: rule.hosts.map(\.raw).joined(separator: "\n"), chips: [chip(rule.action)]).with { $0.isCode = true }
    }

    // MARK: One rule

    /// Lines of text, each read as one value; the first that cannot be read is named.
    private struct Lines<Value> {
        var values: [Value] = []
        var bad: String?

        init(_ text: String, _ read: (String) -> Value?) {
            for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
                if let value = read(line) { values.append(value) } else if bad == nil { bad = line }
            }
        }
    }

    private func action(_ chosen: FirewallRules.Action, _ set: @escaping (FirewallRules.Action) -> Void) -> Row { .pick(L("Action"), [(.drop, "DROP"), (.allow, "ALLOW")], chosen) { set($0) } }

    private func editor(_ make: @escaping (_ close: @escaping () -> Void) -> Form) {
        var page: FormPage!
        page = FormPage { make { self.program.places.close(page.id) } }
        program.places.open(page, .here)
    }

    private func edit(_ rule: FirewallRules.Packet) {
        let draft = RuleDraft(rule, rule.endpoints.map(\.description).joined(separator: "\n"))
        editor { close in
            let lines = Lines(draft.text, FirewallEndpoint.init)
            let note = [lines.bad.map { L("\"\($0)\" can't be read") }, L("One per line, for example 192.168.1.0/24, 0.0.0.0/0:5353, [::/0]:5353, *:6881-6889. * means all of IPv4 and IPv6."),
                        draft.rule.direction == .inbound ? L("The port is the one on this device that is connected to.") : nil].compactMap { $0 }.joined(separator: "\n")
            return Form(L("L3 Rule"), leading: Action(L("Cancel")) { close() }, bar: [Action(L("Save"), isEnabled: !lines.values.isEmpty && lines.bad == nil, isBold: true) {
                draft.rule.endpoints = lines.values
                self.rules.packets.put(draft.rule)
                close()
            }]) {
                Group {
                    Row.pick(L("Direction"), [(.outbound, L("Outbound")), (.inbound, L("Inbound"))], draft.rule.direction) { draft.rule.direction = $0 }
                    Row.pick(L("Protocol"), [(.any, "TCP + UDP"), (.tcp, "TCP"), (.udp, "UDP")], draft.rule.transport) { draft.rule.transport = $0 }
                    self.action(draft.rule.action) { draft.rule.action = $0 }
                }
                Group(draft.rule.direction == .outbound ? "dst" : "src", note: note, isBad: lines.bad != nil) { Row.field(nil, draft.text, lines: 5, isCode: true) { draft.text = $0 } }
            }
        }
    }

    private func edit(_ rule: FirewallRules.Name) {
        let draft = RuleDraft(rule, rule.hosts.map(\.raw).joined(separator: "\n"))
        editor { close in
            let lines = Lines(draft.text, HostPattern.rule)
            let note = [lines.bad.map { L("\"\($0)\" isn't a domain") }, L("One per line, for example example.com, *.example.com (includes example.com itself), *.")].compactMap { $0 }.joined(separator: "\n")
            return Form(L("L4 Rule"), leading: Action(L("Cancel")) { close() }, bar: [Action(L("Save"), isEnabled: !lines.values.isEmpty && lines.bad == nil, isBold: true) {
                draft.rule.hosts = lines.values
                self.rules.names.put(draft.rule)
                close()
            }]) {
                Group { self.action(draft.rule.action) { draft.rule.action = $0 } }
                Group(L("Domains"), note: note, isBad: lines.bad != nil) { Row.field(nil, draft.text, lines: 5, isCode: true) { draft.text = $0 } }
            }
        }
    }
}

extension Array {
    /// The one at a place goes to another.
    mutating func shift(_ from: Int, _ to: Int) {
        guard indices.contains(from), indices.contains(to) else { return }
        insert(remove(at: from), at: to)
    }
}

private extension Array where Element: Identifiable {
    /// In the place of the one with its id, else last.
    mutating func put(_ element: Element) {
        if let i = firstIndex(where: { $0.id == element.id }) { self[i] = element } else { append(element) }
    }
}
