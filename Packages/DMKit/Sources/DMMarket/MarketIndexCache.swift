import Foundation

/// The last verified index of each market, on disk. The app shows it before (or without) a fetch
/// and keeps applying its minimum versions, so a revocation it has seen once survives restarts and
/// offline launches. Every successful fetch overwrites the file.
///
/// Only indexes that passed `MarketClient.fetchIndex` (signature, expiry, serial) are written, and
/// the app's own container is trusted, so loading does not verify again. An expired cached index is
/// still loaded: its revocations do not get less true with age.
public struct MarketIndexCache: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func save(_ index: MarketIndex) throws {
        guard let file = file(for: index.market.id) else { throw MarketError.invalidIndex("invalid market id") }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try index.encoded().write(to: file, options: .atomic)
        } catch {
            throw MarketError.fileSystem("Cannot write \(file.path): \(error.localizedDescription)")
        }
    }

    public func load(marketID: String) -> MarketIndex? {
        guard let file = file(for: marketID), let data = try? Data(contentsOf: file),
              let index = try? MarketIndex.decode(data), index.market.id == marketID else { return nil }
        return index
    }

    /// Every cached index, including those of markets the user has since removed.
    public func loadAll() -> [MarketIndex] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted()
            .compactMap { load(marketID: String($0.dropLast(5))) }
    }

    public func remove(marketID: String) {
        guard let file = file(for: marketID) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private func file(for marketID: String) -> URL? {
        MarketValidation.isValidID(marketID) ? directory.appendingPathComponent("\(marketID).json") : nil
    }
}
