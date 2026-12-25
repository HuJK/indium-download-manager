import SwiftUI
import DMCore

/// One firewall's rules: the app's, a plugin's or a task's, all in the same form (user decision 2026-12-23).
/// L3 rules look at addresses and ports, L4 rules at host names; a connection must pass every firewall it
/// goes through.
struct FirewallView: View {
    enum Owner {
        /// Settings > Firewall. The App Store build's fixed rule is shown first and cannot be changed.
        case app
        /// What the plugin declared follows the user's rules, read-only; the rest is refused.
        case plugin(declared: FirewallRules, name: String, pages: Bool)
        /// Of a task about to be made.
        case task
    }

    let owner: Owner
    @Binding var rules: FirewallRules
    @State private var packet: FirewallRules.Packet?
    @State private var name: FirewallRules.Name?
    @State private var deletion: Deletion?

    private var fixed: [FirewallRules.Packet] { if case .app = owner { BuildFlavor.current.fixedFirewallRules } else { [] } }
    private var declared: FirewallRules { if case .plugin(let rules, _, _) = owner { rules } else { FirewallRules() } }
    private var refusesRest: Bool { declared.fallback == .drop }

    var body: some View {
        List {
            Section {
                ForEach(fixed) { rule in LockedRow(label: L("Fixed rule")) { PacketRow(rule: rule) } }
                ForEach(rules.packets) { rule in
                    Button { packet = rule } label: { PacketRow(rule: rule) }.tint(.primary)
                        .swipeActions { deleteButton(rule.endpoints.map(\.description)) { rules.packets.removeAll { $0.id == rule.id } } }
                }
                .onDelete { places in
                    ask(places.map { rules.packets[$0].endpoints.map(\.description) }) { rules.packets.remove(atOffsets: places) }
                }
                .onMove { rules.packets.move(fromOffsets: $0, toOffset: $1) }
                ForEach(declared.packets) { rule in LockedRow(label: L("Declared by the plug-in")) { PacketRow(rule: rule) } }
                Button("Add L3 Rule") { packet = FirewallRules.Packet(endpoints: []) }
            } header: {
                Text("L3 Firewall")
            } footer: {
                Text("Checks the resolved IP address and the port.")
            }
            Section {
                ForEach(rules.names) { rule in
                    Button { name = rule } label: { NameRow(rule: rule) }.tint(.primary)
                        .swipeActions { deleteButton(rule.hosts.map(\.description)) { rules.names.removeAll { $0.id == rule.id } } }
                }
                .onDelete { places in ask(places.map { rules.names[$0].hosts.map(\.description) }) { rules.names.remove(atOffsets: places) } }
                .onMove { rules.names.move(fromOffsets: $0, toOffset: $1) }
                ForEach(declared.names) { rule in LockedRow(label: L("Declared by the plug-in")) { NameRow(rule: rule) } }
                Button("Add L4 Rule") { name = FirewallRules.Name(hosts: []) }
            } header: {
                Text("L4 Firewall")
            } footer: {
                Text("Checks the domain. The first match from the top applies. If either L3 or L4 blocks, the connection is blocked. If nothing matches: \(refusesRest ? L("Block") : L("Allow")).")
            }
            switch owner {
            case .app: EmptyView()
            case .plugin(_, let name, let pages):
                Section {} footer: {
                    Text([declared.isEmpty ? nil : L("Rules with a lock are declared by \"\(name)\"."),
                          pages ? L("Pages in its browser follow only your rules; if nothing matches, they are allowed.") : nil].compactMap { $0 }.joined(separator: "\n"))
                }
            case .task:
                Section {} footer: {
                    Text("The app's own firewall has to allow the connection too.")
                }
            }
        }
        .navigationTitle("Firewall||settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if !rules.isEmpty { EditButton() } }
        .asks($deletion)
        .sheet(item: $packet) { rule in
            PacketEditor(rule: rule) { rules.packets.put($0) }
        }
        .sheet(item: $name) { rule in
            NameEditor(rule: rule) { rules.names.put($0) }
        }
    }

    private func deleteButton(_ rule: [String], delete: @escaping @MainActor () -> Void) -> some View {
        Button { ask([rule], delete: delete) } label: { Label("Delete", systemImage: "trash") }.tint(.red).labelStyle(.iconOnly)
    }

    private func ask(_ rules: [[String]], delete: @escaping @MainActor () -> Void) {
        deletion = Deletion(title: L("Delete \"\(rules.joined().joined(separator: ", "))\"?"), button: L("Delete"), action: delete)
    }
}

private extension Array where Element: Identifiable {
    /// In the place of the one with its id, else last.
    mutating func put(_ element: Element) {
        if let i = firstIndex(where: { $0.id == element.id }) { self[i] = element } else { append(element) }
    }
}

private struct LockedRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content
    var body: some View {
        HStack {
            content
            Spacer()
            Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityLabel(label)
        }
    }
}

extension FirewallRules {
    /// "Unrestricted", or how many rules there are.
    var summary: String { isEmpty ? L("Unrestricted") : L("\(count: packets.count + names.count) rules") }
}

private extension FirewallRules.Action {
    var title: String { self == .drop ? "DROP" : "ALLOW" }
}

private struct ActionLabel: View {
    let action: FirewallRules.Action
    var body: some View {
        Text(action.title).font(.caption.weight(.semibold).monospaced()).foregroundStyle(action == .drop ? .red : .green)
    }
}

private struct PacketRow: View {
    let rule: FirewallRules.Packet

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ActionLabel(action: rule.action)
                Text(rule.direction == .outbound ? "Outbound" : "Inbound")
                if rule.transport != .any { Text(rule.transport.rawValue.uppercased()).foregroundStyle(.secondary) }
            }
            Text(verbatim: rule.endpoints.map(\.description).joined(separator: "\n"))
                .font(.footnote.monospaced()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct NameRow: View {
    let rule: FirewallRules.Name

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ActionLabel(action: rule.action)
            Text(verbatim: rule.hosts.map(\.raw).joined(separator: "\n")).font(.footnote.monospaced()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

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

private struct LinesField: View {
    @Binding var text: String
    var keyboard = UIKeyboardType.asciiCapable
    var body: some View {
        TextEditor(text: $text)
            .font(.body.monospaced())
            .frame(minHeight: 110)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(keyboard)
    }
}

private struct PacketEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var rule: FirewallRules.Packet
    @State private var text: String
    private let save: (FirewallRules.Packet) -> Void

    init(rule: FirewallRules.Packet, save: @escaping (FirewallRules.Packet) -> Void) {
        self.save = save
        _rule = State(initialValue: rule)
        _text = State(initialValue: rule.endpoints.map(\.description).joined(separator: "\n"))
    }

    var body: some View {
        let lines = Lines(text, FirewallEndpoint.init)
        NavigationStack {
            Form {
                Section {
                    Picker("Direction", selection: $rule.direction) {
                        Text("Outbound").tag(FirewallRules.Packet.Direction.outbound)
                        Text("Inbound").tag(FirewallRules.Packet.Direction.inbound)
                    }
                    Picker("Protocol", selection: $rule.transport) {
                        Text("TCP + UDP").tag(FirewallRules.Packet.Transport.any)
                        Text("TCP").tag(FirewallRules.Packet.Transport.tcp)
                        Text("UDP").tag(FirewallRules.Packet.Transport.udp)
                    }
                    ActionPicker(action: $rule.action)
                }
                Section {
                    LinesField(text: $text)
                } header: {
                    Text(rule.direction == .outbound ? "dst" : "src")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let bad = lines.bad { Text(verbatim: L("\"\(bad)\" can't be read")).foregroundStyle(.red) }
                        Text(verbatim: L("One per line, for example 192.168.1.0/24, 0.0.0.0/0:5353, [::/0]:5353, *:6881-6889. * means all of IPv4 and IPv6."))
                        if rule.direction == .inbound { Text("The port is the one on this device that is connected to.") }
                    }
                }
            }
            .windowTitle("L3 Rule")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        rule.endpoints = lines.values
                        save(rule)
                        dismiss()
                    }
                    .disabled(lines.values.isEmpty || lines.bad != nil)
                }
            }
        }
    }
}

private struct NameEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var rule: FirewallRules.Name
    @State private var text: String
    private let save: (FirewallRules.Name) -> Void

    init(rule: FirewallRules.Name, save: @escaping (FirewallRules.Name) -> Void) {
        self.save = save
        _rule = State(initialValue: rule)
        _text = State(initialValue: rule.hosts.map(\.raw).joined(separator: "\n"))
    }

    var body: some View {
        let lines = Lines(text, HostPattern.rule)
        NavigationStack {
            Form {
                Section { ActionPicker(action: $rule.action) }
                Section {
                    LinesField(text: $text, keyboard: .default)
                } header: {
                    Text("Domains")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let bad = lines.bad { Text(verbatim: L("\"\(bad)\" isn't a domain")).foregroundStyle(.red) }
                        Text(verbatim: L("One per line, for example example.com, *.example.com (includes example.com itself), *."))
                    }
                }
            }
            .windowTitle("L4 Rule")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        rule.hosts = lines.values
                        save(rule)
                        dismiss()
                    }
                    .disabled(lines.values.isEmpty || lines.bad != nil)
                }
            }
        }
    }
}

private struct ActionPicker: View {
    @Binding var action: FirewallRules.Action
    var body: some View {
        Picker("Action", selection: $action) {
            Text("DROP").tag(FirewallRules.Action.drop)
            Text("ALLOW").tag(FirewallRules.Action.allow)
        }
    }
}
