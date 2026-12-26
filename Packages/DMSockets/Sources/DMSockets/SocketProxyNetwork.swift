import Crypto
import CTLS
import DMCore
import DMSniff
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#elseif os(Windows)
import WinSDK
#endif

/// The key of one run and the leaf certificates it signs for the web pages' proxy. It is made in memory and never stored; each
/// leaf, one per host, carries it as its own public key, so a certificate of any other run, or of anyone else, never passes.
public final class SocketProxyKey: @unchecked Sendable {
    private let key = P256.Signing.PrivateKey()
    /// The public key as certificates have it (SubjectPublicKeyInfo).
    public var publicKey: Data { key.publicKey.derRepresentation }
    /// ... and its hash (SHA-256), for `HTTPRequest.onlyKey`.
    public var hash: Data { Data(SHA256.hash(data: publicKey)) }
    /// The private key, for the TLS library.
    let der: Data
    private let lock = NSLock()
    private var leaves: [String: Data] = [:]
    private let introduce: (@Sendable (String, Data) async -> Void)?
    private var introductions: [String: Task<Void, Never>] = [:]

    /// - Parameter introduce: called with a host and its leaf (DER) before a client sees it, for an engine that has to be told
    ///   which certificates are good. The client waits.
    public init(introduce: (@Sendable (String, Data) async -> Void)? = nil) {
        der = key.derRepresentation
        self.introduce = introduce
    }

    /// Once per host.
    func introduce(_ host: String) async {
        guard let introduce, let leaf = leaf(for: host) else { return }
        await lock.withLock {
            if let known = introductions[host] { return known }
            let new = Task { await introduce(host, leaf) }
            introductions[host] = new
            return new
        }.value
    }

    /// The certificate (DER) a client sees for a host; "": it named none. Made once per host.
    func leaf(for host: String) -> Data? {
        let host = host.isEmpty ? "localhost" : host.lowercased()
        return lock.withLock {
            if let leaf = leaves[host] { return leaf }
            let now = Date()
            let leaf = try? WebProxyLeaf.der(host: host, publicKey: key.publicKey.x963Representation, serial: (0..<16).map { _ in UInt8.random(in: 0...255) },
                                             notBefore: now.addingTimeInterval(-3600), notAfter: now.addingTimeInterval(397 * 86400)) { [key] in
                try key.signature(for: $0).derRepresentation
            }
            leaves[host] = leaf
            return leaf
        }
    }

    /// Whether a certificate (DER) is one of this key's leaves.
    public func carries(_ leaf: Data) -> Bool {
        var found = [UInt8](repeating: 0, count: 65)
        let isThere = !leaf.isEmpty && leaf.withUnsafeBytes { indium_certificate_key($0.bindMemory(to: UInt8.self).baseAddress!, CLong($0.count), &found) } == 1
        return isThere && Data(found) == key.publicKey.x963Representation
    }
}

/// Why the system does not trust a server, by the certificates it sent (DER, its own first) and its name; nil: it does. For a system
/// that only answers the app itself (Android: Java). It may take a while.
public typealias SocketTrust = @Sendable (_ chain: [Data], _ host: String) -> WebProxyDistrust?

/// The proxy's connections and TLS with the system's sockets and OpenSSL.
public final class SocketProxyNetwork: WebProxyNetwork {
    private let key: SocketProxyKey
    private let authorities: String?
    private let trust: SocketTrust?

    /// - Parameters:
    ///   - authorities: the certificates to trust (a PEM file); nil: the system's.
    ///   - trust: asked instead, where it is there.
    public init(key: SocketProxyKey, authorities: String? = nil, trust: SocketTrust? = nil) { (self.key, self.authorities, self.trust) = (key, authorities, trust) }

    public func listen(_ accept: @escaping @Sendable (any WebProxyLink) -> Void, failed: @escaping @Sendable () -> Void) async throws -> any WebProxyListener {
        try SocketListener(accept, failed: failed)
    }

    public func endTLS(of stream: WebProxyStream, host: String) async throws -> any WebProxyLink {
        await key.introduce(host)
        let link = stream.link as! SocketLink, begun = stream.buffer
        stream.buffer.removeAll()
        try await link.endTLS(key, for: host, begun: begun)
        return link
    }

    public func link(to host: String, port: UInt16, tls: WebProxyTLS?, patience: Int?) -> any WebProxyLink {
        SocketLink(to: host, port: port, tls: tls, patience: patience, authorities: authorities, trust: trust)
    }

    public func isOwn(_ leaf: Data) -> Bool { key.carries(leaf) }
    public func decoder(_ coding: String) -> (any WebProxyContentDecoding)? { ContentDecoder(coding) }

    public func failure(of error: any Error) -> URLError.Code {
        switch error {
        case let error as URLError: error.code
        case SocketError.noSuchHost: .cannotFindHost
        case SocketError.timedOut, SocketError.system(ETIMEDOUT): .timedOut
        case SocketError.tls: .secureConnectionFailed
        default: .cannotConnectToHost
        }
    }
}

/// Undoes one content coding: `gzip`, `deflate`, `br`.
final class ContentDecoder: WebProxyContentDecoding {
    private let decoder: OpaquePointer

    init?(_ coding: String) {
        guard let decoder = indium_decoder_new(coding) else { return nil }
        self.decoder = decoder
    }

    deinit { indium_decoder_free(decoder) }

    func feed(_ data: Data) throws -> Data {
        var out = Data(), room = [UInt8](repeating: 0, count: 64 << 10)
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var at = 0
            while true {
                var used: Int32 = 0
                let made = indium_decode(decoder, bytes.baseAddress.map { $0 + at }, Int32(bytes.count - at), &used, &room, Int32(room.count))
                guard made >= 0 else { throw WebProxyContentCoding.Corrupt() }
                at += Int(used)
                out.append(contentsOf: room.prefix(Int(made)))
                if used == 0, made == 0 { return }
            }
        }
        return out
    }

    func finish() throws -> Data {
        guard indium_decoder_whole(decoder) == 1 else { throw WebProxyContentCoding.Corrupt() }
        return Data()
    }
}

/// What a certificate says of itself.
public struct SocketCertificate {
    public var name: String?
    public var isSelfSigned: Bool
    public var validUntil: Date?

    /// Nil: it is none (DER).
    public init?(_ der: Data) {
        var name = [CChar](repeating: 0, count: 256), until: Int64 = 0, isSelfSigned: Int32 = 0
        let isOne = !der.isEmpty && der.withUnsafeBytes { bytes in
            var seconds: CLongLong = 0
            defer { until = Int64(seconds) }
            return indium_certificate_facts(bytes.bindMemory(to: UInt8.self).baseAddress!, CLong(bytes.count), &name, Int32(name.count), &seconds, &isSelfSigned)
        } == 1
        guard isOne else { return nil }
        let text = String(cString: name)
        self.name = text.isEmpty ? nil : text
        self.isSelfSigned = isSelfSigned == 1
        validUntil = until == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(until))
    }
}
