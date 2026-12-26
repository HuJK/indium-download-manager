import DMCore
import SwiftUI

/// The last entries of a plugin's log, or of the app's, newest first.
struct LogView: View {
    let lines: [LogLine]
    let clear: () -> Void

    var body: some View {
        List {
            if lines.isEmpty {
                Text("No Log Entries").foregroundStyle(.secondary)
            }
            ForEach(Array(lines.enumerated().reversed()), id: \.offset) { _, line in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(line.time, format: .dateTime.month().day().hour().minute().second())
                        Text(line.by == .app ? L("App") : L("Plug-in"))
                        Text(verbatim: line.level.rawValue)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    Text(line.text).font(.caption.monospaced()).foregroundStyle(color(line.level)).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("Log")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Clear", action: clear).disabled(lines.isEmpty)
            }
            ToolbarItem(placement: .secondaryAction) {
                ShareLink(item: lines.map(\.shared).joined(separator: "\n"))
            }
        }
    }

    private func color(_ level: PluginLogLevel) -> Color {
        switch level {
        case .debug, .info: .primary
        case .warn: .orange
        case .error, .fatal: .red
        }
    }
}

/// The app's own log. It is no part of what the view model watches: read when the page opens.
struct AppLogView: View {
    @Environment(AppModel.self) private var model
    @State private var lines: [LogLine] = []

    var body: some View {
        LogView(lines: lines) {
            model.log.clear()
            lines = []
        }
        .onAppear { lines = model.log.lines }
    }
}

extension View {
    /// What the user has to know, whatever is on the screen.
    func appNotice() -> some View { modifier(AppNoticeAlert()) }
}

private struct AppNoticeAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.alert(model.notice?.title ?? "", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } }), presenting: model.notice) { notice in
            if let action = notice.action { Button(action) { notice.act(model) } }
            Button("OK", role: .cancel) {}
        } message: { Text($0.text) }
    }
}
