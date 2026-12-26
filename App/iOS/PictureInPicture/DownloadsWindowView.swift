import DMCore
import SwiftUI

/// What the Picture in Picture window shows, ready to draw.
struct DownloadsWindowContent {
    struct Row: Identifiable {
        let id: UUID
        let title: String
        /// "2.1 MB / 6 MB"
        let size: String
        let fraction: Double?
        /// Speed and time left; only the window with a single row has room for it.
        let rate: String?

        /// Without a size there is no percentage, only how much there is.
        var progress: String { fraction.map { "\(Int($0 * 100))%" } ?? size }
    }

    /// More would be too small to read.
    static let maxRows = 3

    var rows: [Row] = []
    var active = 0
    var waiting = 0
    /// All of them together.
    var rate: String?
    var fraction: Double?
    /// Nothing runs any more: what became of it, and of which download.
    var outcome: TaskState?
    var outcomeTitle = ""
}

/// Drawn into a picture (`DownloadsWindow`), so only shapes and text: `ImageRenderer` has no system controls.
struct DownloadsWindowView: View {
    static let size = CGSize(width: 256, height: 144)
    let content: DownloadsWindowContent

    var body: some View {
        Group {
            if let outcome = content.outcome {
                ending(outcome)
            } else if content.active == 1, let row = content.rows.first {
                VStack(alignment: .leading, spacing: 4) {
                    header
                    Spacer(minLength: 0)
                    single(row)
                }
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    header
                    ForEach(content.rows) { small($0) }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(white: 0.11))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        // The picture is scaled with the window, not with the text size setting.
        .dynamicTypeSize(.large)
    }

    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
            // In words where they fit, which depends on the language.
            ViewThatFits(in: .horizontal) {
                Text(counts).lineLimit(1)
                HStack(spacing: 4) {
                    if content.active > 0 { Text(L("\(count: content.active) downloading")).lineLimit(1) }
                    waitingNumber
                }
                HStack(spacing: 4) {
                    Text(verbatim: "\(content.active)")
                    waitingNumber
                }
            }
            Spacer(minLength: 4)
            if let rate = content.rate { Text(rate).monospacedDigit().lineLimit(1).layoutPriority(1) }
        }
        .font(.system(size: 12, weight: .semibold))
    }

    private var counts: String {
        var parts: [String] = []
        if content.active > 0 { parts.append(L("\(count: content.active) downloading")) }
        if content.waiting > 0 { parts.append(L("\(count: content.waiting) queued")) }
        return parts.joined(separator: " \u{00B7} ")
    }

    @ViewBuilder
    private var waitingNumber: some View {
        if content.waiting > 0 {
            Image(systemName: "clock").foregroundStyle(.secondary).padding(.leading, 4)
            Text(verbatim: "\(content.waiting)").foregroundStyle(.secondary)
        }
    }

    private func single(_ row: DownloadsWindowContent.Row) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(row.title).font(.system(size: 15, weight: .medium)).lineLimit(2).truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
            if let fraction = row.fraction { bar(fraction, height: 6) }
            HStack {
                Text(row.size).foregroundStyle(.secondary)
                Spacer(minLength: 6)
                if row.fraction != nil { Text(row.progress).fontWeight(.semibold) }
            }
            .font(.system(size: 12).monospacedDigit())
            .lineLimit(1)
            if let rate = row.rate {
                Text(rate).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
            }
        }
    }

    private func small(_ row: DownloadsWindowContent.Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(row.title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(row.progress).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
            }
            .font(.system(size: 12))
            if let fraction = row.fraction { bar(fraction, height: 4) }
        }
    }

    private func bar(_ fraction: Double, height: CGFloat) -> some View {
        GeometryReader { space in
            Capsule().fill(.white.opacity(0.2))
            // Never shorter than it is high: that would not be a capsule.
            Capsule().fill(.tint).frame(width: max(height, space.size.width * min(1, max(0, fraction))))
        }
        .frame(height: height)
    }

    private func ending(_ outcome: TaskState) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol(outcome)).font(.system(size: 34)).foregroundStyle(outcome.color)
            Text(outcome.label).font(.system(size: 16, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
            Text(content.outcomeTitle).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func symbol(_ outcome: TaskState) -> String {
        switch outcome {
        case .completed, .seeding: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        case .needsUser: "questionmark.bubble.fill"
        case .needsForeground, .paused, .queued, .downloading: "pause.circle.fill"
        }
    }
}
