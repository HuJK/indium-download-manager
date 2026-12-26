import CIndiumTLS
import Crypto
import DMSniff
import Foundation
#if canImport(Android)
import Android
#elseif canImport(Glibc)
import Glibc
#endif

/// The key of one run of the app, and the certificates it signs for the web pages' proxy. It is made in memory and never
/// stored, and each certificate, one per host, carries it as its own public key: only the app's own pages accept them.
public final class ProxyKey: @unchecked Sendable {
    private let key = P256.Signing.PrivateKey()
    /// PKCS #8.
    let privateKey: Data
    /// The public key as certificates have it (SubjectPublicKeyInfo).
    public var publicKey: Data { key.publicKey.derRepresentation }
    /// ... and its hash, for `HTTPRequest.onlyKey`.
    public var hash: Data { Data(SHA256.hash(data: publicKey)) }
    private let lock = NSLock()
    private var leaves: [String: Data] = [:]

    public init() { privateKey = key.derRepresentation }

    func leaf(for host: String) -> Data? {
        let host = host.lowercased()
        return lock.withLock {
            if let leaf = leaves[host] { return leaf }
            let now = Date(), serial = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
            let leaf = try? WebProxyLeaf.der(host: host, publicKey: key.publicKey.x963Representation, serial: serial, notBefore: now.addingTimeInterval(-3600),
                                             notAfter: now.addingTimeInterval(397 * 86400)) { try key.signature(for: $0).derRepresentation }
            leaves[host] = leaf
            return leaf
        }
    }

    func made(_ leaf: Data) -> Bool { lock.withLock { leaves.values.contains(leaf) } }
}

/// The local proxy's connections on POSIX sockets, with BoringSSL.
public final class SocketNetwork: WebProxyNetwork {
    private let key: ProxyKey
    /// Why the device does not trust a server's certificates (its own first) for a host; nil: it does. It may take a while.
    private let trust: @Sendable ([Data], String) -> WebProxyDistrust?
    private static let waiting = DispatchQueue(label: "indium.connect", attributes: .concurrent)

    public init(_ key: ProxyKey, trust: @escaping @Sendable ([Data], String) -> WebProxyDistrust?) { (self.key, self.trust) = (key, trust) }

    private final class Listener: WebProxyListener, @unchecked Sendable {
        let port: UInt16
        private let source: any DispatchSourceRead
        init(_ fd: Int32, _ port: UInt16, _ queue: DispatchQueue, _ accept: @escaping @Sendable (any WebProxyConnection) -> Void, _ failed: @escaping @Sendable () -> Void) {
            self.port = port
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setCancelHandler { closeSocket(fd) }
            source.setEventHandler { [source] in
                while true {
                    let new = SocketNetwork.accept(fd)
                    if new >= 0 { accept(SocketConnection(new)); continue }
                    if [EAGAIN, EWOULDBLOCK, EINTR, ECONNABORTED, EMFILE, ENFILE].contains(errno) { return }
                    source.cancel()
                    return failed()
                }
            }
            source.resume()
        }

        func isListening() async -> Bool {
            await withCheckedContinuation { done in
                SocketNetwork.waiting.async { [port] in
                    let fd = try? Sockets.connect("127.0.0.1", port: port, seconds: 2)
                    if let fd { closeSocket(fd) }
                    done.resume(returning: fd != nil)
                }
            }
        }

        func cancel() { source.cancel() }
    }

    fileprivate static func accept(_ fd: Int32) -> Int32 {
        #if canImport(Android)
        Android.accept4(fd, nil, nil, Int32(O_CLOEXEC))
        #else
        Glibc.accept(fd, nil, nil)
        #endif
    }

    public func listen(_ queue: DispatchQueue, accept: @escaping @Sendable (any WebProxyConnection) -> Void, failed: @escaping @Sendable () -> Void) async throws -> any WebProxyListener {
        let (fd, port) = try Sockets.listen()
        return Listener(fd, port, queue, accept, failed)
    }

    public func serve(_ connection: any WebProxyConnection, beginning: Data) async throws -> any WebProxyConnection {
        try await TLSConnection.server(connection, beginning: beginning, key: key)
    }

    public func connect(_ host: String, port: UInt16, seconds: Int?, secure: (name: String, judge: WebProxyJudge)?) async throws -> any WebProxyConnection {
        let connection = try await withCheckedThrowingContinuation { (done: CheckedContinuation<SocketConnection, any Error>) in
            Self.waiting.async { done.resume(with: Result { SocketConnection(try Sockets.connect(host, port: port, seconds: seconds ?? 60)) }) }
        }
        guard let secure else { return connection }
        do {
            return try await TLSConnection.client(connection, name: secure.name, trust: trust, judge: secure.judge)
        } catch {
            connection.close()
            throw error
        }
    }

    public func isOwn(_ leaf: Data) -> Bool { key.made(leaf) }

    public func failure(of error: any Error) -> URLError.Code {
        switch error as? SocketFailure {
        case .noSuchHost: .cannotFindHost
        case .system(ETIMEDOUT): .timedOut
        case .tls: .secureConnectionFailed
        default: .cannotConnectToHost
        }
    }

    public func decoder(_ coding: String) -> (any WebProxyDecoder)? { Decoder(coding) }

    private final class Decoder: WebProxyDecoder {
        private let decoder: OpaquePointer
        init?(_ coding: String) {
            guard let decoder = indium_decoder_new(coding) else { return nil }
            self.decoder = decoder
        }
        deinit { indium_decoder_free(decoder) }

        private func feed(_ data: Data, isEnd: Bool) throws -> Data {
            var out = Data()
            let good = withUnsafeMutablePointer(to: &out) { out in
                data.withUnsafeBytes { bytes in
                    indium_decoder_feed(decoder, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, isEnd ? 1 : 0, { out, bytes, count in
                        out!.assumingMemoryBound(to: Data.self).pointee.append(bytes, count: count)
                    }, out)
                }
            }
            guard good == 1 else { throw WebProxyCorrupt() }
            return out
        }
        func feed(_ data: Data) throws -> Data { try feed(data, isEnd: false) }
        func finish() throws -> Data { try feed(Data(), isEnd: true) }
    }
}
