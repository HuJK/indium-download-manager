#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import DMMarket
import Foundation

/// An author who signs release commits as git does, without running git (`GitAuthor` runs the real one).
struct TestAuthor {
    private let secret = Curve25519.Signing.PrivateKey()

    var key: AuthorKey { try! AuthorKey(raw: secret.publicKey.rawRepresentation) }

    func commit(for data: Data) throws -> ReleaseCommit { try commit("Release\n\nBundle-Digest: sha256:\(Digest.sha256Hex(data))\n") }

    func commit(_ message: String) throws -> ReleaseCommit {
        let head = "tree \(String(repeating: "4", count: 40))\nauthor A <a@example.invalid> 1800000000 +0000\ncommitter A <a@example.invalid> 1800000000 +0000\n"
        let payload = Data("\(head)\n\(message)".utf8)
        let string = SSHReader.string
        var signed = Data("SSHSIG".utf8)
        for part in [Data("git".utf8), Data(), Data("sha512".utf8), Data(SHA512.hash(data: payload))] { signed.append(string(part)) }
        let algorithm = string(Data("ssh-ed25519".utf8))
        var blob = Data("SSHSIG".utf8) + Data([0, 0, 0, 1]) + string(algorithm + string(key.raw))
        for part in [Data("git".utf8), Data(), Data("sha512".utf8), algorithm + string(try secret.signature(for: signed))] { blob.append(string(part)) }
        let armor = ["-----BEGIN SSH SIGNATURE-----", blob.base64EncodedString(), "-----END SSH SIGNATURE-----"].joined(separator: "\n ")
        return try ReleaseCommit(raw: Data("\(head)gpgsig \(armor)\n\n\(message)".utf8))
    }
}
