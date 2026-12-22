@testable import DMMarket
import XCTest

/// The author's release commit (plan section 15), made by the real git and ssh-keygen.
final class AuthorSignatureTests: XCTestCase {
    private let digest = String(repeating: "ab", count: 32)

    func testAReleaseCommitSignedWithSSHIsAccepted() throws {
        let author = try GitAuthor(in: makeTemporaryDirectory())
        let commit = try author.commit("Release 1.0.0\n\nBundle-Digest: sha256:\(digest)")
        XCTAssertEqual(commit.release.id, commit.id, "the name is the commit's own hash")
        XCTAssertEqual(commit.release.digest, digest)
        XCTAssertNoThrow(try commit.release.verify(commit: commit.id, key: author.key, bundleSHA256: digest))
        XCTAssertEqual(author.key.fingerprint, author.printedFingerprint, "as ssh-keygen prints it")
        XCTAssertEqual(try AuthorKey(openSSH: author.key.openSSH), author.key)
    }

    func testWhatIsRefused() throws {
        let author = try GitAuthor(in: makeTemporaryDirectory()), other = try GitAuthor(in: makeTemporaryDirectory())
        let good = try author.commit("Release\n\nBundle-Digest: sha256:\(digest)")
        func check(_ commit: GitAuthor.Commit, id: String? = nil, key: AuthorKey? = nil, bundle: String? = nil,
                   _ expected: AuthorSignatureError, line: UInt = #line) {
            XCTAssertThrowsError(try commit.release.verify(commit: id ?? commit.id, key: key ?? author.key, bundleSHA256: bundle ?? digest), line: line) {
                XCTAssertEqual($0 as? AuthorSignatureError, expected, line: line)
            }
        }
        let another = String(repeating: "cd", count: 32), zero = String(repeating: "0", count: 40)
        check(good, bundle: another, .otherBundle(signed: digest, actual: another))
        check(good, id: zero, .wrongCommit(expected: zero, found: good.id))
        check(good, key: other.key, .wrongKey(expected: other.key.fingerprint, found: author.key.fingerprint))
        check(try author.commit("Nothing about a bundle"), .noDigest)
        check(try author.commit("Two\n\nBundle-Digest: sha256:\(digest)\nBundle-Digest: sha256:\(another)"), .noDigest)
        check(try author.commit("Short\n\nBundle-Digest: sha256:abc"), .noDigest)
        check(try author.commit("Unsigned\n\nBundle-Digest: sha256:\(digest)", signed: false), .unsigned)

        // The message changed after signing: another commit, and even under its own name not signed.
        let changed = String(decoding: good.release.raw, as: UTF8.self).replacingOccurrences(of: digest, with: another)
        let forged = try ReleaseCommit(raw: Data(changed.utf8))
        XCTAssertThrowsError(try forged.verify(commit: forged.id, key: author.key, bundleSHA256: another)) {
            XCTAssertEqual($0 as? AuthorSignatureError, .invalidSignature)
        }
    }

    func testOtherKindsOfKeysAreRefused() {
        for text in ["", "ssh-ed25519", "ssh-rsa AAAAB3NzaC1yc2E=", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5", "ssh-ed25519 !!!"] {
            XCTAssertThrowsError(try AuthorKey(openSSH: text), text)
        }
        XCTAssertThrowsError(try ReleaseCommit(raw: Data("not a commit".utf8)))
        XCTAssertThrowsError(try ReleaseCommit(raw: Data(repeating: 0x20, count: ReleaseCommit.maxSize + 1)))
    }
}

/// What an update is held against in the app.
final class InstalledReleaseTests: XCTestCase {
    private func release(_ version: String, by author: TestAuthor, _ release: MarketEntry.Release = .init(origin: .build), signed: Data? = nil) throws -> InstalledRelease {
        let data = Data(version.utf8), commit = try author.commit(for: signed ?? data)
        var release = release
        release.authorKey = author.key.openSSH
        release.commit = commit.raw.base64EncodedString()
        return try InstalledRelease(MarketEntry(id: "demo", name: "Demo", version: version, summary: "", author: "", envs: [],
                                                source: .init(repo: "https://github.com/a/b", commit: commit.id), release: release,
                                                bundle: .init(sha256: Digest.sha256Hex(data), size: 1, urls: ["https://a.test/x"])))
    }

    func testUpdatesNeedTheSameAuthor() throws {
        let author = TestAuthor(), first = try release("1.0", by: author), newer = try release("2.0", by: author)
        XCTAssertEqual(first.authorFingerprint, author.key.fingerprint)
        XCTAssertNoThrow(try first.check(update: newer))
        XCTAssertThrowsError(try first.check(update: try release("1.1", by: TestAuthor()))) { XCTAssertEqual($0 as? InstalledRelease.Refusal, .otherAuthor) }
        XCTAssertThrowsError(try newer.check(update: first)) { XCTAssertEqual($0 as? InstalledRelease.Refusal, .older(installed: "2.0")) }
        // A signature that does not fit never gets this far.
        XCTAssertThrowsError(try release("1.0", by: author, signed: Data("other".utf8)))
    }

    func testAWeakerUpdateIsNoticed() throws {
        let author = TestAuthor()
        func make(_ origin: MarketEntry.Release.Origin, closed: Bool = false, by: String? = nil) throws -> InstalledRelease {
            try release("1", by: author, .init(origin: origin, closedSource: closed, verified: by.map { .init(by: $0) }))
        }
        let built = try make(.build), prebuilt = try make(.prebuilt), verified = try make(.prebuilt, by: "someone"), closed = try make(.prebuilt, closed: true)
        XCTAssertTrue(built.isWeakened(by: prebuilt))
        XCTAssertFalse(built.isWeakened(by: verified))
        XCTAssertTrue(verified.isWeakened(by: prebuilt))
        XCTAssertFalse(prebuilt.isWeakened(by: built))
        XCTAssertTrue(prebuilt.isWeakened(by: closed))
        XCTAssertFalse(closed.isWeakened(by: closed))
    }
}
