// SPDX-License-Identifier: GPL-2.0-or-later

import DMSniff
import Foundation
import Network
import Security

/// The key of one guest's run and the leaf certificates it signs for the
/// web views' proxy (`WebProxyServer`). The key is a P-256 key made in
/// memory when the run's first proxy starts; it is never stored, and each
/// leaf, one per host, carries it as its own public key. The device's web
/// views accept a server's certificate as the proxy's only when the leaf's
/// key is this key (`carries`), so a certificate of any other run, or of
/// anyone else, never passes.
public final class WebProxyKey: @unchecked Sendable {
    private let privateKey: SecKey
    /// The public key in X9.63 form (04 || X || Y).
    public let publicKey: Data
    private let lock = NSLock()
    private var leaves: [String: SecIdentity] = [:]

    public init() throws {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                                         kSecAttrKeySizeInBits as String: 256,
                                         kSecAttrIsPermanent as String: false]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(key),
              let bytes = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?
        else { throw error!.takeRetainedValue() as Error }
        privateKey = key
        self.publicKey = bytes
    }

    /// The identity a TLS server shows for `host`: a leaf of this key, made
    /// once per host.
    public func identity(host: String) -> SecIdentity? {
        let host = host.lowercased()
        lock.lock()
        defer { lock.unlock() }
        if let identity = leaves[host] { return identity }
        let now = Date()
        var serial = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, serial.count, &serial) == errSecSuccess,
              let der = try? WebProxyLeaf.der(host: host, publicKey: publicKey, serial: serial,
                                              notBefore: now.addingTimeInterval(-3600),
                                              notAfter: now.addingTimeInterval(397 * 86400), sign: sign),
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let identity = SecIdentityCreate(nil, certificate, privateKey)
        else { return nil }
        leaves[host] = identity
        return identity
    }

    /// How many leaves the key has signed.
    public var leafCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return leaves.count
    }

    private func sign(_ data: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, data as CFData,
                                                    &error) as Data?
        else { throw error!.takeRetainedValue() as Error }
        return signature
    }

    /// Whether the server certificate of `trust` is one of this key's leaves.
    public func carries(_ trust: SecTrust) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            return false
        }
        return carries(leaf)
    }

    /// The same for its DER.
    public func carries(_ leaf: Data) -> Bool { SecCertificateCreateWithData(nil, leaf as CFData).map { carries($0) } ?? false }

    public func carries(_ certificate: SecCertificate) -> Bool {
        guard let key = SecCertificateCopyKey(certificate),
              let bytes = SecKeyCopyExternalRepresentation(key, nil) as Data?
        else { return false }
        return bytes == publicKey
    }
}
