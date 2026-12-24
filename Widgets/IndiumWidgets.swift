import ActivityKit
import SwiftUI
import WidgetKit

@main
struct IndiumWidgets: WidgetBundle {
    var body: some Widget {
        DownloadsLiveActivity()
    }
}

/// Lock Screen and Dynamic Island views of the downloads Live Activity.
struct DownloadsLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadsActivityAttributes.self) { context in
            LockScreenView(state: context.state)
                .padding()
                .activityBackgroundTint(nil)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("\(context.state.activeCount)", systemImage: symbol(context.state))
                        .font(.headline)
                        .foregroundStyle(.tint)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let percent = percent(context.state) { Text(percent).font(.headline.monospacedDigit()) }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title(context.state)).font(.subheadline).lineLimit(1)
                        ProgressBar(state: context.state)
                        Text(detail(context.state)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: symbol(context.state))
                    .foregroundStyle(.tint)
            } compactTrailing: {
                Text(percent(context.state) ?? ActivityBytes.string(context.state.receivedBytes)).font(.caption.monospacedDigit())
            } minimal: {
                ProgressRing(state: context.state)
            }
        }
    }
}

private struct LockScreenView: View {
    let state: DownloadsActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: symbol(state))
                    .foregroundStyle(.tint)
                Text(title(state)).font(.headline).lineLimit(1)
                Spacer()
                if let percent = percent(state) { Text(percent).font(.headline.monospacedDigit()) }
            }
            ProgressBar(state: state)
            Text(detail(state)).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct ProgressBar: View {
    let state: DownloadsActivityAttributes.ContentState

    var body: some View {
        // None while a size is unknown: an empty bar looks like 0%.
        if let fraction = state.outcome == .completed ? 1 : state.fraction { ProgressView(value: fraction) }
    }
}

private struct ProgressRing: View {
    let state: DownloadsActivityAttributes.ContentState

    var body: some View {
        if let fraction = state.outcome == .completed ? 1 : state.fraction {
            ProgressView(value: fraction)
                .progressViewStyle(.circular)
                .tint(.accentColor)
        } else {
            Image(systemName: symbol(state)).foregroundStyle(.tint)
        }
    }
}

private func symbol(_ state: DownloadsActivityAttributes.ContentState) -> String {
    switch state.outcome {
    case nil: "arrow.down.circle.fill"
    case .completed: "checkmark.circle.fill"
    case .failed: "exclamationmark.circle.fill"
    case .needsUser: "questionmark.bubble.fill"
    case .needsForeground, .paused: "pause.circle.fill"
    }
}

private func title(_ state: DownloadsActivityAttributes.ContentState) -> String {
    switch state.outcome {
    case nil: state.title
    case .completed: String(localized: "Download Complete")
    case .failed: String(localized: "Download Failed")
    case .needsUser: String(localized: "Needs You")
    case .needsForeground, .paused: String(localized: "Paused")
    }
}

/// Nil while a size is unknown.
private func percent(_ state: DownloadsActivityAttributes.ContentState) -> String? {
    if state.outcome == .completed { return "100%" }
    return state.fraction.map { "\(Int($0 * 100))%" }
}

private func detail(_ state: DownloadsActivityAttributes.ContentState) -> String {
    switch state.outcome {
    case .completed: return String(localized: "All done")
    case .failed, .needsUser, .paused: return state.title
    case .needsForeground: return String(localized: "Open Indium to continue")
    case nil: break
    }
    var parts = [String(localized: "\(state.activeCount) downloading")]
    if state.waitingCount > 0 { parts.append(String(localized: "\(state.waitingCount) queued")) }
    if let expected = state.expectedBytes {
        parts.append("\(ActivityBytes.string(state.receivedBytes)) / \(ActivityBytes.string(expected))")
    } else {
        parts.append(ActivityBytes.string(state.receivedBytes))
    }
    if state.needsUserCount > 0 { parts.append(String(localized: "\(state.needsUserCount) need you")) }
    if state.needsForegroundCount > 0 { parts.append(String(localized: "\(state.needsForegroundCount) need the app open")) }
    return parts.joined(separator: " \u{00B7} ")
}
