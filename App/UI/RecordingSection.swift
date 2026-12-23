import DMCore
import SwiftUI
import WebKit

/// A recording's part of its task page: how far it is, the page itself, and the end.
struct RecordingSection: View {
    @Environment(AppModel.self) private var model
    let task: DownloadTask

    var body: some View {
        if let session = model.recordings.session(task.id) {
            Section("錄製") {
                LabeledContent(session.duration > 0 ? "進度" : "已錄") {
                    Text(session.duration > 0 ? "\(Self.time(session.position)) / \(Self.time(session.duration))" : Self.time(session.position))
                        .monospacedDigit()
                }
                NavigationLink {
                    RecordingPageView(session: session, title: task.title)
                } label: {
                    Label("打開網頁", systemImage: "play.rectangle")
                }
                Button { model.recordings.finish(task.id) } label: {
                    Label("到這裡為止，存成影片", systemImage: "stop.circle")
                }
            }
        } else if model.recordings.isSaving(task.id) {
            Section("錄製") {
                HStack { ProgressView(); Text("正在存成影片…").foregroundStyle(.secondary) }
            }
        } else if model.recordings.hasLeft(task.id) {
            Section {
                Button { model.recordings.finish(task.id) } label: {
                    Label("把收到的部分存成影片", systemImage: "square.and.arrow.down")
                }
            } header: {
                Text("錄製")
            } footer: {
                if let error = task.entries.first?.error { Text(error) }
            }
        }
    }

    static func time(_ seconds: Double) -> String {
        let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3600 ? .hourMinuteSecond : .minuteSecond
        return Duration.seconds(max(0, seconds)).formatted(.time(pattern: pattern))
    }
}

/// The recorded page, as it was in the browser; its player shows no picture. Left again, it goes on behind
/// the app's screens.
private struct RecordingPageView: View {
    let session: RecordingSession
    let title: String

    var body: some View {
        RecordingWebView(session: session)
            .ignoresSafeArea(.container, edges: .bottom)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
    }
}

private struct RecordingWebView: UIViewRepresentable {
    let session: RecordingSession

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        guard let webView = session.tab.webView else { return view }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.isUserInteractionEnabled = true
        webView.accessibilityElementsHidden = false
        webView.frame = view.bounds
        view.addSubview(webView)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        // Shown somewhere else already: it stays there.
        if let webView = coordinator.session.tab.webView, webView.superview === view { coordinator.session.park() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    final class Coordinator {
        let session: RecordingSession
        init(session: RecordingSession) { self.session = session }
    }
}
