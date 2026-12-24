#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// An author's release key: an SSH Ed25519 public key, as in `~/.ssh/id_ed25519.pub`
/// ("ssh-ed25519 AAAA... comment"). Written in the registry entry, and remembered by the app.
public struct AuthorKey: Hashable, Sendable {
    /// The 32 raw bytes.
    public let raw: Data

    public init(raw: Data) throws {
        guard raw.count == 32 else { throw AuthorSignatureError.badKey }
        self.raw = raw
    }

    /// Only plain Ed25519 keys: git also signs with RSA, ECDSA and hardware keys, which the app does not read.
    public init(openSSH text: String) throws {
        let fields = text.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 2, fields[0] == "ssh-ed25519", let blob = Data(base64Encoded: String(fields[1])) else {
            throw AuthorSignatureError.badKey
        }
        try self.init(blob: blob)
    }

    init(blob: Data) throws {
        var reader = SSHReader(blob)
        guard try reader.string() == Data("ssh-ed25519".utf8) else { throw AuthorSignatureError.badKey }
        try self.init(raw: try reader.string())
        guard reader.isAtEnd else { throw AuthorSignatureError.badKey }
    }

    /// "ssh-ed25519 AAAA..." without a comment: the one form that is stored and compared.
    public var openSSH: String { "ssh-ed25519 " + blob.base64EncodedString() }

    /// As `ssh-keygen -lf` prints it: "SHA256:...".
    public var fingerprint: String {
        "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    private var blob: Data { SSHReader.string(Data("ssh-ed25519".utf8)) + SSHReader.string(raw) }
}

/// Why an author's signature was not accepted.
public enum AuthorSignatureError: Error, Equatable, Sendable {
    case badKey
    case badCommit(String)
    case wrongCommit(expected: String, found: String)
    case unsigned
    case unsupportedSignature
    case wrongKey(expected: String, found: String)
    case invalidSignature
    /// The commit does not say which bundle it releases (no `Bundle-Digest` line, or an unreadable one).
    case noDigest
    case otherBundle(signed: String, actual: String)
}

extension AuthorSignatureError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .badKey: return "The author key is not an SSH Ed25519 public key (\"ssh-ed25519 AAAA...\")."
        case .badCommit(let why): return "The release commit cannot be read: \(why)."
        case .wrongCommit(let expected, let found): return "The release commit is \(found), not \(expected)."
        case .unsigned: return "The release commit is not signed."
        case .unsupportedSignature: return "The release commit is not signed with an SSH Ed25519 key (git config gpg.format ssh)."
        case .wrongKey(let expected, let found): return "The release commit is signed by \(found), not by the plugin's author key \(expected)."
        case .invalidSignature: return "The release commit's signature does not match its content."
        case .noDigest: return "The release commit needs exactly one line \"Bundle-Digest: sha256:<64 hex digits>\"."
        case .otherBundle(let signed, let actual): return "The author signed the bundle \(signed), but this one is \(actual)."
        }
    }
}

/// The git commit an author releases a plugin with (plan section 15): signed with their SSH key, its
/// message names the bundle (`Bundle-Digest: sha256:...`). The signature covers the message, so a store
/// cannot put the author's name on another file.
public struct ReleaseCommit: Sendable {
    public static let digestKey = "Bundle-Digest"
    public static let maxSize = 64 << 10

    /// The commit object's content, as `git cat-file commit` prints it.
    public let raw: Data
    private let signedPart: Data
    private let signature: String?
    /// The bundle the message names; nil without such a line.
    public let digest: String?
    /// The message has a `Bundle-Digest` line that is not usable (malformed, or more than one).
    public let hasBadDigest: Bool

    public init(raw: Data) throws {
        guard raw.count <= Self.maxSize else { throw AuthorSignatureError.badCommit("it is too large") }
        self.raw = raw
        let newline = UInt8(ascii: "\n")
        var signed = Data(), armor: [Data] = [], inSignature = false, found = 0
        var rest = raw[...]
        var message = Data()
        // Headers end at the first empty line; a header goes on in lines that start with a space.
        while true {
            guard let end = rest.firstIndex(of: newline) else { throw AuthorSignatureError.badCommit("no message") }
            let line = rest[rest.startIndex..<end]
            rest = rest[rest.index(after: end)...]
            if line.isEmpty {
                signed.append(newline)
                signed.append(contentsOf: rest)
                message = Data(rest)
                break
            }
            if line.first == UInt8(ascii: " "), inSignature {
                armor.append(Data(line.dropFirst()))
                continue
            }
            inSignature = line.starts(with: Data("gpgsig ".utf8))
            if inSignature {
                found += 1
                armor.append(Data(line.dropFirst("gpgsig ".utf8.count)))
                continue
            }
            signed.append(contentsOf: line)
            signed.append(newline)
        }
        guard raw.starts(with: Data("tree ".utf8)), found <= 1 else { throw AuthorSignatureError.badCommit("not a git commit") }
        signedPart = signed
        signature = found == 0 ? nil : armor.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")

        let lines = String(decoding: message, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.lowercased().hasPrefix(Self.digestKey.lowercased() + ":") }
        let values = lines.map { $0.dropFirst(Self.digestKey.count + 1).trimmingCharacters(in: .whitespaces) }
        if values.count == 1, values[0].hasPrefix("sha256:"), MarketValidation.isLowerHex(String(values[0].dropFirst(7)), length: 64) {
            digest = String(values[0].dropFirst(7))
            hasBadDigest = false
        } else {
            digest = nil
            hasBadDigest = !values.isEmpty
        }
    }

    /// The commit's SHA-1 name, from its content.
    public var id: String {
        var hash = Insecure.SHA1()
        hash.update(data: Data("commit \(raw.count)\0".utf8))
        hash.update(data: raw)
        return Digest.hex(hash.finalize())
    }

    /// The commit is `commit`, `key` signed it, and it names the bundle with this SHA-256.
    public func verify(commit: String, key: AuthorKey, bundleSHA256: String) throws {
        guard id == commit else { throw AuthorSignatureError.wrongCommit(expected: commit, found: id) }
        guard let signature else { throw AuthorSignatureError.unsigned }
        let parsed = try SSHSignature(armored: signature)
        guard parsed.key == key else {
            throw AuthorSignatureError.wrongKey(expected: key.fingerprint, found: parsed.key.fingerprint)
        }
        guard parsed.isValid(for: signedPart) else { throw AuthorSignatureError.invalidSignature }
        guard let digest else { throw AuthorSignatureError.noDigest }
        guard digest == bundleSHA256 else { throw AuthorSignatureError.otherBundle(signed: digest, actual: bundleSHA256) }
    }
}

/// An armored SSH signature (OpenSSH's PROTOCOL.sshsig) made by git, which signs in the namespace "git".
struct SSHSignature {
    let key: AuthorKey
    private let hash: String
    private let signature: Data

    init(armored: String) throws {
        let begin = "-----BEGIN SSH SIGNATURE-----", end = "-----END SSH SIGNATURE-----"
        let text = armored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(begin), text.hasSuffix(end),
              let blob = Data(base64Encoded: text.dropFirst(begin.count).dropLast(end.count).filter { !$0.isWhitespace }),
              blob.starts(with: Data("SSHSIG".utf8)) else { throw AuthorSignatureError.unsupportedSignature }
        do {
            var reader = SSHReader(Data(blob.dropFirst(6)))
            guard try reader.uint32() == 1 else { throw AuthorSignatureError.unsupportedSignature }
            key = try AuthorKey(blob: try reader.string())
            guard try reader.string() == Data("git".utf8) else { throw AuthorSignatureError.unsupportedSignature }
            _ = try reader.string() // reserved
            hash = String(decoding: try reader.string(), as: UTF8.self)
            var inner = SSHReader(try reader.string())
            guard try inner.string() == Data("ssh-ed25519".utf8) else { throw AuthorSignatureError.unsupportedSignature }
            signature = try inner.string()
            guard signature.count == 64, inner.isAtEnd, reader.isAtEnd, ["sha256", "sha512"].contains(hash) else {
                throw AuthorSignatureError.unsupportedSignature
            }
        } catch {
            throw AuthorSignatureError.unsupportedSignature
        }
    }

    func isValid(for message: Data) -> Bool {
        let digest = hash == "sha512" ? Data(SHA512.hash(data: message)) : Data(SHA256.hash(data: message))
        var signed = Data("SSHSIG".utf8)
        for part in [Data("git".utf8), Data(), Data(hash.utf8), digest] { signed.append(SSHReader.string(part)) }
        guard let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key.raw) else { return false }
        return publicKey.isValidSignature(signature, for: signed)
    }
}

/// SSH's wire format: big-endian lengths before strings.
struct SSHReader {
    private var data: Data

    init(_ data: Data) { self.data = Data(data) }

    var isAtEnd: Bool { data.isEmpty }

    mutating func uint32() throws -> UInt32 {
        guard data.count >= 4 else { throw AuthorSignatureError.badKey }
        let value = data.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        data = Data(data.dropFirst(4))
        return value
    }

    mutating func string() throws -> Data {
        let count = Int(try uint32())
        guard count <= data.count else { throw AuthorSignatureError.badKey }
        defer { data = Data(data.dropFirst(count)) }
        return Data(data.prefix(count))
    }

    static func string(_ bytes: Data) -> Data {
        let count = UInt32(bytes.count)
        return Data([UInt8(truncatingIfNeeded: count >> 24), UInt8(truncatingIfNeeded: count >> 16),
                     UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count)]) + bytes
    }
}
