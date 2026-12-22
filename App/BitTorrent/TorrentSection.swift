#if HAS_BITTORRENT
import SwiftUI
import DMCore
import TorrentKit

/// BitTorrent details of one task: speeds, peers, share ratio, seeding control, magnet link.
struct TorrentSection: View {
    @Environment(AppModel.self) private var model
    let task: DownloadTask
    let engine: TorrentEngine

    var body: some View {
        if model.isAwaitingFileSelection(task.id), task.entries.allSatisfy({ model.torrentFileIndex($0) != nil }) {
            FileChoiceSection(task: task)
        }
        Section("BitTorrent") {
            if let status = engine.torrentStatus(for: task.id) {
                LabeledContent("libtorrent", value: describe(status))
                if let error = status.error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            if let stats = engine.stats[task.id] {
                LabeledContent("下載速度", value: rate(stats.downloadRate))
                LabeledContent("上傳速度", value: rate(stats.uploadRate))
                LabeledContent("連線", value: "\(stats.peers) 個 peer（\(stats.seeds) 個完整來源）")
                LabeledContent("已上傳", value: Bytes.string(stats.uploadedBytes))
                LabeledContent("分享率", value: stats.shareRatio.formatted(.number.precision(.fractionLength(2))))
            }
            if task.state == .seeding {
                Button { model.stopSeeding(task.id) } label: { Label("停止做種", systemImage: "stop.circle") }
            } else if task.state == .completed {
                Button { model.startSeeding(task.id) } label: { Label("繼續做種", systemImage: "arrow.up.circle") }
            }
            if let magnet = engine.magnetLink(for: task.id) {
                ShareLink(item: magnet) { Label("分享磁力連結", systemImage: "link") }
            }
        }
    }

    private func rate(_ bytesPerSecond: Int) -> String { Bytes.rate(bytesPerSecond) }

    /// A torrent added with "pick the files first": every file with a switch, then start.
    private struct FileChoiceSection: View {
        @Environment(AppModel.self) private var model
        let task: DownloadTask
        @State private var skipped: Set<Int> = []

        var body: some View {
            let indices = task.entries.compactMap { model.torrentFileIndex($0) }
            Section {
                ForEach(task.entries) { entry in
                    if let index = model.torrentFileIndex(entry) {
                        Toggle(isOn: Binding(get: { !skipped.contains(index) },
                                             set: { if $0 { skipped.remove(index) } else { skipped.insert(index) } })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.path.isEmpty ? entry.name : entry.path + "/" + entry.name).lineLimit(2)
                                if let size = entry.expectedBytes {
                                    Text(Bytes.string(size)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Button {
                    model.selectTorrentFiles(task.id, indices: Set(indices).subtracting(skipped))
                } label: {
                    Label("下載選取的檔案", systemImage: "arrow.down.circle")
                }
                .disabled(Set(indices).subtracting(skipped).isEmpty)
            } header: {
                Text("選擇要下載的檔案")
            } footer: {
                let size = task.entries.filter { model.torrentFileIndex($0).map { !skipped.contains($0) } ?? false }
                    .compactMap(\.expectedBytes).reduce(0, +)
                Text("已選 \(Bytes.string(size))；沒選的檔案不下載。")
            }
        }
    }

    private func describe(_ status: TorrentStatus) -> String {
        let state: String
        switch status.state {
        case .checkingFiles, .checkingResumeData: state = "檢查檔案中"
        case .downloadingMetadata: state = "取得種子資訊中"
        case .downloading: state = "下載中"
        case .finished: state = "已完成選取的檔案"
        case .seeding: state = "做種中"
        }
        return status.isPaused ? state + "（已暫停）" : state
    }
}
#endif
