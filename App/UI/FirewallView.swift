import SwiftUI
import DMCore

/// 設定 → 防火牆設定 (user decision 2026-12-22): L3 rules look at addresses and ports, L4 rules at host
/// names. The App Store build's fixed rule is shown first and cannot be changed.
struct FirewallView: View {
    @Environment(AppModel.self) private var model
    @State private var packet: FirewallRules.Packet?
    @State private var name: FirewallRules.Name?

    var body: some View {
        List {
            Section {
                ForEach(BuildFlavor.current.fixedFirewallRules) { rule in
                    HStack {
                        PacketRow(rule: rule)
                        Spacer()
                        Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityLabel("固定的規則")
                    }
                }
                ForEach(model.firewall.packets) { rule in
                    Button { packet = rule } label: { PacketRow(rule: rule) }.tint(.primary)
                }
                .onDelete { model.firewall.packets.remove(atOffsets: $0) }
                .onMove { model.firewall.packets.move(fromOffsets: $0, toOffset: $1) }
                Button("加入 L3 規則") { packet = FirewallRules.Packet(endpoints: []) }
            } header: {
                Text("L3 防火牆")
            } footer: {
                Text("比對解析後的 IP 和埠。")
            }
            Section {
                ForEach(model.firewall.names) { rule in
                    Button { name = rule } label: { NameRow(rule: rule) }.tint(.primary)
                }
                .onDelete { model.firewall.names.remove(atOffsets: $0) }
                .onMove { model.firewall.names.move(fromOffsets: $0, toOffset: $1) }
                Button("加入 L4 規則") { name = FirewallRules.Name(hosts: []) }
            } header: {
                Text("L4 防火牆")
            } footer: {
                Text("比對網域。由上往下，第一條符合的生效；都不符合就放行。")
            }
        }
        .navigationTitle("防火牆設定")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if model.firewall.packets.count + model.firewall.names.count > 0 { EditButton() } }
        .sheet(item: $packet) { PacketEditor(rule: $0) }
        .sheet(item: $name) { NameEditor(rule: $0) }
    }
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
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var rule: FirewallRules.Packet
    @State private var text: String

    init(rule: FirewallRules.Packet) {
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
                        if let bad = lines.bad { Text(verbatim: "看不懂「\(bad)」").foregroundStyle(.red) }
                        Text(verbatim: "一行一個，例如 192.168.1.0/24、0.0.0.0/0:5353、[::/0]:5353、*:6881-6889。* 是所有 IPv4 和 IPv6。")
                        if rule.direction == .inbound { Text("埠是這台裝置上被連的那個埠。") }
                    }
                }
            }
            .navigationTitle("L3 規則")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("儲存") {
                        rule.endpoints = lines.values
                        if let i = model.firewall.packets.firstIndex(where: { $0.id == rule.id }) {
                            model.firewall.packets[i] = rule
                        } else {
                            model.firewall.packets.append(rule)
                        }
                        dismiss()
                    }
                    .disabled(lines.values.isEmpty || lines.bad != nil)
                }
            }
        }
    }
}

private struct NameEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var rule: FirewallRules.Name
    @State private var text: String

    init(rule: FirewallRules.Name) {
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
                    Text("網域")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let bad = lines.bad { Text(verbatim: "「\(bad)」不是網域").foregroundStyle(.red) }
                        Text(verbatim: "一行一個，例如 example.com、*.example.com（包含 example.com 自己）、*。")
                    }
                }
            }
            .navigationTitle("L4 規則")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("儲存") {
                        rule.hosts = lines.values
                        if let i = model.firewall.names.firstIndex(where: { $0.id == rule.id }) {
                            model.firewall.names[i] = rule
                        } else {
                            model.firewall.names.append(rule)
                        }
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
