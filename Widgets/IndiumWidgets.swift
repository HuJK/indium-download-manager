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
                    Label("\(context.state.activeCount)", systemImage: "arrow.down.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.tint)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let percent = percent(context.state) { Text(percent).font(.headline.monospacedDigit()) }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(context.state.title).font(.subheadline).lineLimit(1)
                        ProgressBar(state: context.state)
                        Text(detail(context.state)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.finished ? "checkmark.circle.fill" : "arrow.down.circle.fill")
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
                Image(systemName: state.finished ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(.tint)
                Text(state.finished ? "下載完成" : state.title).font(.headline).lineLimit(1)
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
        if let fraction = state.finished ? 1 : state.fraction { ProgressView(value: fraction) }
    }
}

private struct ProgressRing: View {
    let state: DownloadsActivityAttributes.ContentState

    var body: some View {
        if let fraction = state.finished ? 1 : state.fraction {
            ProgressView(value: fraction)
                .progressViewStyle(.circular)
                .tint(.accentColor)
        } else {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
        }
    }
}

/// Nil while a size is unknown.
private func percent(_ state: DownloadsActivityAttributes.ContentState) -> String? {
    if state.finished { return "100%" }
    return state.fraction.map { "\(Int($0 * 100))%" }
}

private func detail(_ state: DownloadsActivityAttributes.ContentState) -> String {
    if state.finished { return "全部完成" }
    var parts = ["\(state.activeCount) 個下載中"]
    if state.waitingCount > 0 { parts.append("\(state.waitingCount) 個排隊中") }
    if let expected = state.expectedBytes {
        parts.append("\(ActivityBytes.string(state.receivedBytes)) / \(ActivityBytes.string(expected))")
    } else {
        parts.append(ActivityBytes.string(state.receivedBytes))
    }
    if state.needsForegroundCount > 0 { parts.append("\(state.needsForegroundCount) 個需要 app 執行中") }
    return parts.joined(separator: "・")
}
