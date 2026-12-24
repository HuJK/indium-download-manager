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
        Section("BitTorrent") {
            if let status = engine.torrentStatus(for: task.id) {
                LabeledContent("libtorrent", value: describe(status))
                if let error = status.error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            if let stats = engine.stats[task.id] {
                LabeledContent("Download Speed", value: rate(stats.downloadRate))
                LabeledContent("Upload Speed", value: rate(stats.uploadRate))
                LabeledContent("Connections", value: L("Peers: \(stats.peers) (seeds: \(stats.seeds))"))
                LabeledContent("Uploaded", value: Bytes.string(stats.uploadedBytes))
                LabeledContent("Share Ratio", value: stats.shareRatio.formatted(.number.precision(.fractionLength(2))))
            }
            if task.state == .seeding {
                Button { model.stopSeeding(task.id) } label: { Label("Stop Seeding", systemImage: "stop.circle") }
            } else if task.state == .completed {
                Button { model.startSeeding(task.id) } label: { Label("Resume Seeding", systemImage: "arrow.up.circle") }
            }
            if let magnet = engine.magnetLink(for: task.id) {
                ShareLink(item: magnet) { Label("Share Magnet Link", systemImage: "link") }
            }
        }
    }

    private func rate(_ bytesPerSecond: Int) -> String { Bytes.rate(bytesPerSecond) }
}

private func describe(_ status: TorrentStatus) -> String {
    let state: String
    switch status.state {
    case .checkingFiles, .checkingResumeData: state = L("Checking files")
    case .downloadingMetadata: state = L("Getting torrent info")
    case .downloading: state = L("Downloading")
    case .finished: state = L("Selected files finished")
    case .seeding: state = L("Seeding")
    }
    return status.isPaused ? L("\(state) (paused)") : state
}
#endif
