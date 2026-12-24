import SwiftUI
import DMCore

struct TaskRow: View {
    @Environment(AppModel.self) private var model
    let task: DownloadTask

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: task.kind == .folder ? "folder.fill" : "doc.fill")
                .font(.title2)
                .foregroundStyle(task.kind == .folder ? .blue : .secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(task.title)
                        .font(.body)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    EngineBadge(engine: task.engine)
                }
                // No size, no bar: an empty one looks like 0%.
                if task.state != .completed, let fraction = task.fractionCompleted {
                    ProgressView(value: fraction)
                }
                HStack(spacing: 6) {
                    Text(task.state.label).foregroundStyle(task.state.color)
                    Text("\u{00B7}").foregroundStyle(.tertiary)
                    Text(phase ?? sizeText)
                    if task.kind == .folder {
                        Text("\u{00B7}").foregroundStyle(.tertiary)
                        Text("\(task.entries.count) files")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if phase == nil, let rate = model.rateText([task]) {
                    Text(rate).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if let trouble = task.trouble, [.failed, .needsUser].contains(task.state) {
                    Text(trouble).font(.caption).foregroundStyle(task.state.color).lineLimit(2)
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// What the engine is at before there is a size, such as getting the list of files.
    private var phase: String? {
        guard task.state == .downloading, task.receivedBytes == 0, task.expectedBytes == nil else { return nil }
        return model.store.liveProgress[task.id]?.phase.flatMap { $0.isEmpty ? nil : $0 }
    }

    private var sizeText: String {
        let received = Bytes.string(task.receivedBytes)
        guard let total = task.expectedBytes else { return received }
        if task.state == .completed { return Bytes.string(total) }
        return "\(received) / \(Bytes.string(total))"
    }
}

/// Which engine runs the task: a moon for one that goes on in the background, a sun for one that needs the app open.
struct EngineBadge: View {
    let engine: EngineRef

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: engine.backgroundCapable ? "moon.zzz.fill" : "sun.max.fill")
            Text(engine.displayName)
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 7).padding(.vertical, 3)
        .foregroundStyle(engine.backgroundCapable ? Color.blue : Color.orange)
        .background((engine.backgroundCapable ? Color.blue : Color.orange).opacity(0.12), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Engine: \(engine.displayName)")
    }
}

extension TaskKind {
    var label: String {
        switch self {
        case .file: return L("File")
        case .folder: return L("Folder")
        case .unknown: return L("Decided when done")
        }
    }
}

extension TaskState {
    var label: String {
        switch self {
        case .queued: return L("Queued")
        case .downloading: return L("Downloading")
        case .paused: return L("Paused")
        case .needsForeground: return L("Paused - Needs the App Open")
        case .seeding: return L("Seeding")
        case .completed: return L("Done")
        case .failed: return L("Failed")
        case .needsUser: return L("Needs You")
        }
    }

    var color: Color {
        switch self {
        case .downloading, .seeding: return .blue
        case .completed: return .green
        case .failed: return .red
        case .needsForeground, .needsUser: return .orange
        case .queued, .paused: return .secondary
        }
    }
}
