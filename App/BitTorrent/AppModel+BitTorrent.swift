import Foundation
import DMCore
#if HAS_BITTORRENT
import TorrentKit
#endif

// BitTorrent is in the full build only (HAS_BITTORRENT, see project.yml). The Store build keeps
// the same entry points, which explain that BitTorrent is not available.

#if HAS_BITTORRENT
extension AppModel {
    /// Adds a magnet link. One torrent is one task. With `selectFiles` it downloads nothing until
    /// the user picks its files (the new-task window's preview, or the task detail). Returns the task.
    @discardableResult
    func addMagnet(_ link: String, source: TaskSource = TaskSource(), selectFiles: Bool = false,
                   placement: TaskPlacement = TaskPlacement()) throws -> UUID? {
        do {
            return try addTorrent(source: source) {
                try $0.add(magnet: link, source: source, selectFiles: selectFiles, placement: placement)
            }
        } catch TorrentError.alreadyAdded(let existing) {
            // Opening the link again re-supplies its peer addresses (x.pe), which are not kept
            // across launches; useful when there is no tracker or DHT to find them again.
            let peers = URLComponents(string: link)?.queryItems?.filter { $0.name == "x.pe" }.compactMap(\.value) ?? []
            for peer in peers {
                guard let colon = peer.lastIndex(of: ":"), let port = Int(peer[peer.index(after: colon)...]) else { continue }
                let host = peer[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                torrentEngine?.connectPeer(existing, host: host, port: port)
            }
            selectedTab = .downloads
            showBanner("這個種子已經在下載列表：\(store.task(existing)?.title ?? "")")
            return nil
        }
    }

    /// Adds a .torrent file (opened from Files, AirDrop, or downloaded).
    @discardableResult
    func addTorrentFile(_ data: Data, source: TaskSource = TaskSource(), selectFiles: Bool = false,
                        placement: TaskPlacement = TaskPlacement()) throws -> UUID? {
        do {
            return try addTorrent(source: source) {
                try $0.add(torrentFile: data, source: source, selectFiles: selectFiles, placement: placement)
            }
        } catch TorrentError.alreadyAdded(let existing) {
            selectedTab = .downloads
            showBanner("這個種子已經在下載列表：\(store.task(existing)?.title ?? "")")
            return nil
        }
    }

    private func addTorrent(source: TaskSource, _ add: (TorrentEngine) throws -> UUID) throws -> UUID {
        guard let torrentEngine else { throw UserFacingError("BitTorrent 引擎無法啟動") }
        let id = try add(torrentEngine)
        coordinator.adopt(id)
        selectedTab = .downloads
        showBanner("已加入下載：\(store.task(id)?.title ?? "種子")")
        return id
    }

    /// Downloads only these files of a torrent that waits for a choice (libtorrent file indices).
    @discardableResult
    func selectTorrentFiles(_ id: UUID, indices: Set<Int>) -> Bool {
        torrentEngine?.selectFiles(id, indices: indices) ?? false
    }

    /// The window's name and folder for a torrent added for its preview.
    func placeTorrent(_ id: UUID, _ placement: TaskPlacement) { torrentEngine?.place(id, placement) }

    func isAwaitingFileSelection(_ id: UUID) -> Bool { torrentEngine?.isAwaitingSelection(id) ?? false }

    func torrentFileIndex(_ entry: TaskEntry) -> Int? { TorrentEngine.fileIndex(of: entry) }

    func stopSeeding(_ id: UUID) { torrentEngine?.stopSeeding(id) }
    func startSeeding(_ id: UUID) { torrentEngine?.startSeeding(id) }

    /// The engine options the settings of the built-in plugin `builtin/libtorrent` make.
    static func torrentOptions(_ plugins: PluginRegistry) -> TorrentEngine.Options {
        TorrentEngine.Options(settings: plugins.settingValues(for: EngineRef.libtorrent.id))
    }

    /// The user changed a setting of `builtin/libtorrent`. Number fields report every keystroke,
    /// so the engine gets the values once typing pauses (a port is not re-opened per digit).
    func torrentSettingsChanged() {
        torrentSettingsTask?.cancel()
        torrentSettingsTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self else { return }
            self.torrentEngine?.apply(Self.torrentOptions(self.plugins))
        }
    }
}
#else
extension AppModel {
    @discardableResult
    func addMagnet(_ link: String, source: TaskSource = TaskSource(), selectFiles: Bool = false,
                   placement: TaskPlacement = TaskPlacement()) throws -> UUID? {
        throw BuildFlavor.bitTorrentUnavailable
    }

    @discardableResult
    func addTorrentFile(_ data: Data, source: TaskSource = TaskSource(), selectFiles: Bool = false,
                        placement: TaskPlacement = TaskPlacement()) throws -> UUID? {
        throw BuildFlavor.bitTorrentUnavailable
    }

    func selectTorrentFiles(_ id: UUID, indices: Set<Int>) -> Bool { false }
    func placeTorrent(_ id: UUID, _ placement: TaskPlacement) {}
    func isAwaitingFileSelection(_ id: UUID) -> Bool { false }
    func torrentFileIndex(_ entry: TaskEntry) -> Int? { nil }

    // No task can be seeding without BitTorrent.
    func stopSeeding(_ id: UUID) {}
    func startSeeding(_ id: UUID) {}
}
#endif
