// SPDX-License-Identifier: GPL-2.0-or-later

import DMCore
import Foundation

/// One connection, as a platform makes it: bytes in their order, both ways.
public protocol WebProxyLink: AnyObject, Sendable {
    /// Waits until it is there, TLS included.
    func open() async throws
    /// What arrives next; nil at the end. One task reads at a time.
    func receive() async throws -> Data?
    /// Writes queue in order.
    /// - Parameter taken: called once the connection took it, or with why it did not.
    func send(_ data: Data, _ taken: (@Sendable ((any Error)?) -> Void)?)
    /// Ends it after everything written so far.
    func finish()
    /// Ends it now.
    func cancel()
}

/// TLS towards a server.
public struct WebProxyTLS: Sendable {
    /// The name its certificate has to have.
    public var host: String
    /// Whether to go on with the server's certificate (DER). `problem`: why the device does not trust it; nil: it does.
    public var goesOn: @Sendable (_ leaf: Data, _ problem: WebProxyDistrust?) async -> Bool

    public init(host: String, goesOn: @escaping @Sendable (Data, WebProxyDistrust?) async -> Bool) { (self.host, self.goesOn) = (host, goesOn) }
}

/// What listens for the proxy's clients.
public protocol WebProxyListener: AnyObject, Sendable {
    /// The loopback port clients connect to.
    var port: UInt16 { get }
    /// All that have to take connections for the proxy to work.
    var ports: [UInt16] { get }
    func stop()
}

/// Undoes one content coding as the body arrives.
public protocol WebProxyContentDecoding: AnyObject {
    /// The decoded bytes of the next part of the body. Throws `WebProxyContentCoding.Corrupt`.
    func feed(_ data: Data) throws -> Data
    /// The rest, once the body ended.
    func finish() throws -> Data
}

/// What the proxy needs of a platform: its sockets, its TLS and its certificates. What is asked and said over them is the
/// same everywhere (`WebProxyServer`).
public protocol WebProxyNetwork: AnyObject, Sendable {
    /// Listens on loopback, on a port the system picks.
    /// - Parameters:
    ///   - accept: gets each connection, not open yet.
    ///   - failed: it stopped by itself.
    func listen(_ accept: @escaping @Sendable (any WebProxyLink) -> Void, failed: @escaping @Sendable () -> Void) async throws -> any WebProxyListener
    /// A client's connection where TLS begins, its first bytes in `stream.buffer`: what is said in it, with a certificate of the
    /// proxy's own for the host the client names. The rest of the connection is the result's.
    /// - Parameter host: where the client goes; it may name none.
    func endTLS(of stream: WebProxyStream, host: String) async throws -> any WebProxyLink
    /// - Parameter patience: seconds to wait for the connection when there are others to try; nil: as long as the system does.
    func link(to host: String, port: UInt16, tls: WebProxyTLS?, patience: Int?) -> any WebProxyLink
    /// Whether a certificate (DER) is one of the proxy's own.
    func isOwn(_ leaf: Data) -> Bool
    /// Nil for a coding it cannot undo; it can all of `WebProxyContentCoding.decodable`.
    func decoder(_ coding: String) -> (any WebProxyContentDecoding)?
    /// Why a server was not reached.
    func failure(of error: any Error) -> URLError.Code
}

extension WebProxyContentCoding {
    /// The data is not what its coding says.
    public struct Corrupt: Error { public init() {} }
}

/// A connection read as a byte stream with a buffer. One task reads it at a time; writes queue in order.
public final class WebProxyStream: @unchecked Sendable {
    public let link: any WebProxyLink
    public var buffer = Data()
    public private(set) var ended = false

    public init(link: any WebProxyLink) { self.link = link }

    public func open() async throws { try await link.open() }

    /// Reads what arrives next into the buffer; false at the end.
    public func fill() async throws -> Bool {
        if ended { return false }
        do {
            guard let data = try await link.receive() else {
                ended = true
                return false
            }
            buffer.append(data)
            return true
        } catch {
            ended = true
            throw error
        }
    }

    /// The next message head; nil when the connection ends first.
    public func head() async throws -> WebProxyHead? {
        while true {
            if let end = WebProxyHead.end(in: buffer) {
                let data = buffer.prefix(end)
                buffer.removeFirst(end)
                guard let head = WebProxyHead(Data(data)) else { throw WebProxyBodyDecoder.Failure.malformed }
                return head
            }
            if buffer.count > WebProxyHead.limit { throw WebProxyBodyDecoder.Failure.malformed }
            guard try await fill() else { return nil }
        }
    }

    public func write(_ data: Data) {
        guard !data.isEmpty else { return }
        link.send(data, nil)
    }

    /// Writes and waits until the connection took it (Indium): a reader that is slow slows the sender
    /// down, instead of everything piling up in memory, and one that left is an error.
    public func send(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            link.send(data) { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            }
        }
    }

    public func close() {
        ended = true
        link.cancel()
    }

    /// Sends `data`, then closes once the connection took it.
    public func writeThenClose(_ data: Data) {
        ended = true
        link.send(data) { [link] _ in link.cancel() }
    }

    /// Ends the connection after everything written so far (Indium): a cancel right after a write can
    /// lose the write.
    public func finish() {
        ended = true
        link.finish()
    }

    /// Copies what `from` reads to `to` until either ends.
    public static func pump(_ from: WebProxyStream, _ to: WebProxyStream) {
        Task {
            var whole = false
            do {
                while true {
                    if !from.buffer.isEmpty {
                        let bytes = from.buffer
                        from.buffer.removeAll()
                        to.write(bytes)
                    }
                    guard try await from.fill() else { break }
                }
                whole = true
            } catch {}
            // A connection that broke off must not look like one that ended.
            if whole { to.finish() } else { to.close() }
            from.close()
        }
    }
}

public enum WebProxyDial {
    /// Opens a connection to `host`, or to the addresses the gate gives for it, one after another.
    /// `track` keeps the connection for the owner to end; false when the owner has stopped.
    public static func open(_ host: String, port: UInt16, tls: WebProxyTLS?, on network: any WebProxyNetwork, gate: (any WebProxyGate)?, uid: Int = 0,
                            name: String? = nil, track: (any WebProxyLink) -> Bool) async throws -> WebProxyStream {
        // `name`: what the client asked, when `host` stands in for it (tests).
        let addresses = try await gate?.addresses(for: name ?? host, port: port, uid: uid)
        let targets = name != nil && name != host ? [host] : addresses ?? [host]
        var failure: any Error = URLError(.cannotFindHost)
        for target in targets {
            let link = network.link(to: target, port: port, tls: tls, patience: targets.count > 1 ? 8 : nil)
            guard track(link) else { throw CancellationError() }
            let stream = WebProxyStream(link: link)
            do {
                try await stream.open()
                return stream
            } catch {
                if error is CancellationError { throw error }
                failure = error
            }
        }
        throw failure
    }
}
