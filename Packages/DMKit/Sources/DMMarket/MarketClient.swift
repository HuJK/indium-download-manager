import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Fetches signed market indexes and downloads plugin bundles from (possibly untrusted) mirrors.
public final class MarketClient: @unchecked Sendable {
    public static let maxIndexSize: Int64 = 16 << 20
    public static let maxSignatureSize: Int64 = 4096

    private let transport: any HTTPTransport
    private let stateStore: KeyValueStore
    private let archiveLimits: TarArchive.Limits
    private let now: @Sendable () -> Date
    private let serialLock = NSLock()

    /// - Parameters:
    ///   - stateStore: persists the highest index serial seen per market (rollback protection).
    ///   - now: clock used for the expiry check; injectable for tests.
    public init(transport: any HTTPTransport = URLSessionTransport.shared, stateStore: KeyValueStore,
                archiveLimits: TarArchive.Limits = .app,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.stateStore = stateStore
        self.archiveLimits = archiveLimits
        self.now = now
    }

    // MARK: - Index

    /// Fetches index.json and index.json.sig, verifies the signature, checks expiry and refuses
    /// an index whose serial is lower than the last one seen for this market. Equal serials pass.
    public func fetchIndex(_ source: MarketSource) async throws -> MarketIndex {
        let index = try await fetchVerifiedIndex(indexURL: source.indexURL, publicKey: source.publicKey)
        guard index.market.id == source.id else {
            throw MarketError.marketMismatch(expected: source.id, found: index.market.id)
        }
        try recordSerial(index.serial, marketID: source.id)
        return index
    }

    /// Signature and expiry checks only, without serial bookkeeping. Use it when the user adds a
    /// market by URL + key, to learn `market.id` / `market.name` before building a `MarketSource`.
    public func previewIndex(indexURL: URL, publicKey: String) async throws -> MarketIndex {
        try await fetchVerifiedIndex(indexURL: indexURL, publicKey: publicKey)
    }

    public func lastSeenSerial(marketID: String) -> Int? {
        stateStore.get(Self.serialKey(marketID)).flatMap(Int.init)
    }

    /// Drops the rollback state, e.g. when the user removes a market.
    public func forgetMarket(id: String) {
        try? stateStore.remove(Self.serialKey(id))
    }

    private func fetchVerifiedIndex(indexURL: URL, publicKey: String) async throws -> MarketIndex {
        async let indexFetch = fetch(indexURL, limit: Self.maxIndexSize)
        async let signatureFetch = fetch(MarketSource.signatureURL(for: indexURL), limit: Self.maxSignatureSize)
        let (indexData, signatureData) = try await (indexFetch, signatureFetch)

        guard let signature = String(data: signatureData, encoding: .utf8) else { throw MarketError.malformedSignature }
        try MarketVerifier.verify(indexData: indexData, signature: signature, publicKey: publicKey)
        let index = try MarketIndex.decode(indexData)
        guard index.expiresAt > now() else { throw MarketError.expired(expiresAt: index.expiresAt) }
        return index
    }

    private func recordSerial(_ serial: Int, marketID: String) throws {
        try serialLock.withLock {
            if let last = lastSeenSerial(marketID: marketID), serial < last {
                throw MarketError.rollback(lastSeen: last, received: serial)
            }
            // (A list that is good is used, also when this cannot be written down.)
            try? stateStore.set(Self.serialKey(marketID), String(serial))
        }
    }

    private static func serialKey(_ marketID: String) -> String { "market.\(marketID).serial" }

    // MARK: - Bundles

    /// Tries each mirror in order until one serves bytes with the expected size and SHA-256, then
    /// extracts them into a new subdirectory of `directory` and returns that subdirectory.
    public func downloadBundle(_ entry: MarketEntry, into directory: URL) async throws -> URL {
        // The bytes are exactly what the market signed, so other mirrors cannot do better.
        try extract(try await bundleData(entry), entry: entry, into: directory)
    }

    /// The bundle's bytes from the first mirror that serves the right ones.
    public func bundleData(_ entry: MarketEntry) async throws -> Data {
        guard entry.isInstallable, let bundle = entry.bundle else {
            throw MarketError.revoked(id: entry.id, version: entry.version)
        }
        guard !bundle.urls.isEmpty else { throw MarketError.noBundleURLs }
        guard bundle.size <= archiveLimits.maxArchiveSize else {
            throw MarketError.archiveTooLarge(limit: archiveLimits.maxArchiveSize)
        }
        var failures: [MarketError] = []
        for string in bundle.urls {
            try Task.checkCancellation()
            guard let url = URL(string: string) else {
                failures.append(.invalidURL(string))
                continue
            }
            do {
                return try await fetchBundle(url, expected: bundle)
            } catch let error as MarketError {
                // A mirror that is down or serves wrong bytes is skipped; the next one may be fine.
                failures.append(error)
            }
        }
        throw MarketError.allMirrorsFailed(failures)
    }

    /// Checks downloaded bytes against the size and SHA-256 recorded in the signed index.
    public static func verifyBundle(_ data: Data, against bundle: MarketEntry.Bundle) throws {
        guard Int64(data.count) == bundle.size else {
            throw MarketError.sizeMismatch(expected: bundle.size, actual: Int64(data.count))
        }
        let actual = Digest.sha256Hex(data)
        guard actual == bundle.sha256.lowercased() else {
            throw MarketError.hashMismatch(expected: bundle.sha256, actual: actual)
        }
    }

    private func extract(_ data: Data, entry: MarketEntry, into directory: URL) throws -> URL {
        let fm = FileManager.default
        let safeID = MarketValidation.isValidID(entry.id) ? entry.id : "bundle"
        let target = directory.appendingPathComponent("\(safeID)-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
        } catch {
            throw MarketError.fileSystem("Cannot create \(target.path): \(error.localizedDescription)")
        }
        do {
            try TarArchive.extract(data, to: target, limits: archiveLimits)
        } catch {
            try? fm.removeItem(at: target)
            throw error
        }
        return target
    }

    // MARK: - Icons

    /// The picture of a plugin in the list at `list`; nil: it has none.
    public func icon(_ entry: MarketEntry, list: URL) async throws -> Data? {
        guard let name = entry.icon, let url = MarketIcon.url(of: entry, list: list) else { return nil }
        let data = try await fetch(url, limit: MarketIcon.maxSize)
        guard MarketIcon.matches(data, name) else {
            throw MarketError.hashMismatch(expected: name, actual: Digest.sha256Hex(data))
        }
        return data
    }

    // MARK: - HTTP

    /// A file of at most `limit` bytes; redirects are followed (`market-tool`, an author's release).
    public func fetchFile(_ url: URL, limit: Int64) async throws -> Data { try await fetch(url, limit: limit) }

    private func fetch(_ url: URL, limit: Int64) async throws -> Data {
        let (file, size) = try await download(url, limit: limit)
        defer { try? FileManager.default.removeItem(at: file) }
        guard size <= limit else { throw MarketError.responseTooLarge(url: url.absoluteString, limit: limit) }
        return try readFile(file)
    }

    private func fetchBundle(_ url: URL, expected: MarketEntry.Bundle) async throws -> Data {
        let (file, size) = try await download(url, limit: expected.size)
        defer { try? FileManager.default.removeItem(at: file) }
        guard size == expected.size else { throw MarketError.sizeMismatch(expected: expected.size, actual: size) }
        let data = try readFile(file)
        try Self.verifyBundle(data, against: expected)
        return data
    }

    /// Downloads to a temporary file (deleted by the caller) so that an oversized response is
    /// rejected by its size before it is loaded into memory. Stops reading once `limit` is passed.
    /// Redirects are followed: mirrors (GitHub releases, CDNs) often redirect, and the bytes are
    /// checked against the signed index anyway.
    private func download(_ url: URL, limit: Int64) async throws -> (file: URL, size: Int64) {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("market-\(UUID().uuidString.lowercased())")
        do {
            let (response, _) = try await transport.send(HTTPRequest(url: url))
            guard (200..<300).contains(response.status) else {
                response.body.cancel()
                throw MarketError.httpStatus(url: url.absoluteString, status: response.status)
            }
            do {
                let size = try await response.body.write(to: file, limit: limit)
                return (file, size)
            } catch let error as HTTPTransportError where error.kind == .tooLarge {
                try? FileManager.default.removeItem(at: file)
                // One byte over the limit: callers compare the size and report their own error.
                return (file, limit + 1)
            }
        } catch let error as MarketError {
            try? FileManager.default.removeItem(at: file)
            throw error
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: file)
            throw CancellationError()
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw MarketError.network(url: url.absoluteString, message: error.localizedDescription)
        }
    }

    private func readFile(_ file: URL) throws -> Data {
        do {
            // Mapped: a big bundle does not have to fit in memory twice.
            return try Data(contentsOf: file, options: .mappedIfSafe)
        } catch {
            throw MarketError.fileSystem("Cannot read downloaded file: \(error.localizedDescription)")
        }
    }
}
