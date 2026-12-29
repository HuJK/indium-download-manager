import DMCore
import SwiftUI

/// The web page an engine works with (`EnginePage`); a recorder's player shows no picture. For debugging (user decision 2026-12-26):
/// the user may do anything here, above all get a video going that the engine left standing, and is told what can break the task.
/// It comes up from below and is put away again, without an arrow that looks like the web page's way back; the download goes
/// on behind the app's screens.
struct EnginePageView: View {
    private static let issues = URL(string: "https://github.com/HuJK/indium-download-manager/issues")!
    let shown: EnginePage
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeWindow) private var closeWindow
    @State private var explains = false

    @ViewBuilder
    private var recorded: some View {
        if let page = shown.page.web { WebViewHolder(page: page) { shown.gone() } } else { Color.clear }
    }

    var body: some View {
        NavigationStack {
            recorded
                .ignoresSafeArea(.container, edges: .bottom)
                .navigationTitle(shown.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if closeWindow == nil {
                        ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "chevron.down") { dismiss() } }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Link(destination: Self.issues) { Label("Report a Problem", systemImage: "exclamationmark.bubble") }
                    }
                }
        }
        .onAppear { explains = true }
        .alert(shown.about, isPresented: $explains) { Button("OK") {} } message: {
            Text(shown.note)
        }
    }
}
