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
                    EngineBadge(engine: task.engine, state: task.state)
                }
                // No size, no bar: an empty one looks like 0%.
                if task.state != .completed, let fraction = task.fractionCompleted {
                    ProgressView(value: fraction)
                }
                HStack(spacing: 6) {
                    Text(task.state.label).foregroundStyle(task.state.color)
                    Text("·").foregroundStyle(.tertiary)
                    Text(sizeText)
                    if task.kind == .folder {
                        Text("·").foregroundStyle(.tertiary)
                        Text("\(task.entries.count) 個檔案")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let rate = model.rateText([task]) {
                    Text(rate).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if let error = task.entries.first(where: { $0.error != nil })?.error, task.state == .failed {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var sizeText: String {
        let received = Bytes.string(task.receivedBytes)
        guard let total = task.expectedBytes else { return received }
        if task.state == .completed { return Bytes.string(total) }
        return "\(received) / \(Bytes.string(total))"
    }
}

/// Shows which engine runs the task; tapping it explains whether it keeps going in the background.
struct EngineBadge: View {
    let engine: EngineRef
    let state: TaskState
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            HStack(spacing: 3) {
                Image(systemName: engine.backgroundCapable ? "moon.zzz.fill" : "sun.max.fill")
                Text(engine.displayName)
            }
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .foregroundStyle(engine.backgroundCapable ? Color.blue : Color.orange)
            .background((engine.backgroundCapable ? Color.blue : Color.orange).opacity(0.12), in: Capsule())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("引擎：\(engine.displayName)")
        .popover(isPresented: $showing) {
            Text(message)
                .font(.callout)
                .padding()
                .presentationCompactAdaptation(.popover)
        }
    }

    private var message: String {
        if state == .completed { return "已使用 \(engine.displayName) 下載完成" }
        return engine.backgroundCapable
            ? "正在使用 \(engine.displayName) 下載，可背景下載"
            : "正在使用 \(engine.displayName) 下載，請保持前景"
    }
}

extension TaskKind {
    var label: String {
        switch self {
        case .file: return "檔案"
        case .folder: return "資料夾"
        case .unknown: return "完成時決定"
        }
    }
}

extension TaskState {
    var label: String {
        switch self {
        case .queued: return "排隊中"
        case .downloading: return "下載中"
        case .paused: return "已暫停"
        case .needsForeground: return "已暫停・需要前景"
        case .seeding: return "做種中"
        case .completed: return "完成"
        case .failed: return "失敗"
        case .needsUser: return "需要處理"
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
