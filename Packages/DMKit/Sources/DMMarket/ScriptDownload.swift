import DMCore
import Foundation

/// Gets what a userscript is installed from, itself and the files it names: one GET each, without cookies, of at most so many bytes.
public struct ScriptDownload: Sendable {
    private let transport: any HTTPTransport

    /// - Parameter transport: the platform's own, as for the market.
    public init(_ transport: any HTTPTransport) { self.transport = transport }

    public func get(_ url: URL, limit: Int) async throws -> Data {
        let response = try await transport.send(HTTPRequest(url: url, timeout: 30)) { hop in
            guard ["http", "https"].contains(hop.scheme?.lowercased() ?? "") else { throw URLError(.unsupportedURL) }
        }.response
        guard (200..<300).contains(response.status) else {
            response.body.cancel()
            throw UserFacingError(L("\(response.url.host ?? response.url.absoluteString) responded \(response.status)"))
        }
        let tooLarge = UserscriptPackError.tooLarge(url: url.absoluteString, limit: limit)
        if let length = response.expectedLength, length > Int64(limit) {
            response.body.cancel()
            throw tooLarge
        }
        do { return try await response.body.collect(limit: limit) } catch let error as HTTPTransportError where error.kind == .tooLarge { throw tooLarge }
    }

    /// The same for `UserscriptPacker.Fetch`, which waits for it. Not on the main thread, nor on one of Swift's own.
    public func wait(for url: URL, limit: Int) throws -> Data {
        final class Outcome: @unchecked Sendable { var result: Result<Data, any Error>? }
        let outcome = Outcome(), done = DispatchSemaphore(value: 0)
        Task.detached {
            do { outcome.result = .success(try await get(url, limit: limit)) } catch { outcome.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try outcome.result!.get()
    }
}
