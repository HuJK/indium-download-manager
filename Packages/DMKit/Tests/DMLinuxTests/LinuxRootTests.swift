#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import DMCore
@testable import DMLinux
import DMTestSupport
import XCTest

/// A container's root: what is written over the image, what an update leaves, and that all of it is as on Linux.
/// The program inside is `files` (needs Go).
final class LinuxRootTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    #if os(Windows)
    private let python = "python"
    #else
    private let python = "python3"
    #endif

    override func setUpWithError() throws {
        guard LinuxBackend.isAvailable else { throw XCTSkip("no Linux backend on this platform") }
        CrashesAreRecorded.begin
        root = fm.temporaryDirectory.appendingPathComponent("linux-root-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { if let root { try? fm.removeItem(at: root) } }

    private static let source = sourceFile(#filePath).deletingLastPathComponent().appendingPathComponent("files")

    @discardableResult
    private func run(_ words: [String], in folder: URL, _ environment: [String: String] = [:]) throws -> Bool { try Guests.run(words, in: folder, environment) }

    /// The program for the container, in `folder`/bin.
    private func program(into folder: URL) throws {
        try fm.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try Guests.program(Self.source, to: folder.appendingPathComponent("bin/files"))
    }

    /// An archive of a folder, all of it root's.
    private func pack(_ folder: URL, as name: String) throws -> URL {
        let archive = root.appendingPathComponent(name)
        try Guests.pack(folder, to: archive)
        return archive
    }

    private func environment(_ image: URL) throws -> LinuxEnvironment {
        let (size, sha) = try LinuxImageStore.digest(image)
        return LinuxEnvironment(folder: root.appendingPathComponent("Linux"),
                                catalog: LinuxImageCatalog([LinuxImage(name: "alpine:3.22.8", url: image, sha256: sha, size: size)]))
    }

    /// Runs a program in a root and returns what it said.
    private func say(_ words: [String], in guest: String, _ backend: LinuxBackend, _ meanwhile: (Int32) async throws -> Void = { _ in }) async throws -> String {
        let number = try XCTUnwrap(backend.allocate())
        defer { backend.release(number) }
        let output = try OutputPipe()
        defer { output.closeWriter() }
        _ = try await backend.run { try backend.start(number, network: [], root: guest, argv: words, env: ["PATH=/bin", "GOMAXPROCS=1"], output: output.writer) }
        output.closeWriter()
        try await meanwhile(number)
        return await Task.detached {
            var said = Data()
            while let more = output.read() { said += more }
            return String(decoding: said, as: UTF8.self)
        }.value
    }

    /// 2000 operations picked by a seed, on files of two layers, and everything there is once the root was closed and opened
    /// again. What a real Linux said is in `files/linux.txt` (`files/record.sh`).
    func testFilesAreAsOnLinux() async throws {
        #if os(Windows)
        // The library's own test does it there (../../../../Linux/test/ilx_test.c, seeds).
        throw XCTSkip("the files these begin with have modes, which nothing keeps on Windows")
        #endif
        let base = root.appendingPathComponent("base"), over = root.appendingPathComponent("over")
        for folder in [base, over] { try fm.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true) }
        try program(into: base)
        guard try Guests.runHere(Self.source, ["tree", base.appendingPathComponent("w").path]) else { throw XCTSkip("Go missing?") }
        // Every other file is in the upper layer, and below it is something else of that name.
        let names = try fm.subpathsOfDirectory(atPath: base.appendingPathComponent("w").path).sorted()
        for (i, name) in names.enumerated() {
            let below = base.appendingPathComponent("w/" + name), above = over.appendingPathComponent("w/" + name)
            let kind = try fm.attributesOfItem(atPath: below.path)
            if kind[.type] as? FileAttributeType == .typeDirectory {
                try fm.createDirectory(at: above, withIntermediateDirectories: true, attributes: [.posixPermissions: kind[.posixPermissions]!])
            } else if i % 2 == 0, kind[.referenceCount] as? Int == 1 {
                try fm.moveItem(at: below, to: above)
                if i % 4 == 0 { try Data("not this".utf8).write(to: below) } else { try fm.createSymbolicLink(atPath: below.path, withDestinationPath: "nowhere") }
            }
        }
        let image = try pack(base, as: "base.tar.gz"), overlay = try pack(over, as: "over.tar.gz")
        let environment = try environment(image), backend = environment.backend
        let expected = try String(contentsOf: Self.source.appendingPathComponent("linux.txt"), encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ") }
        XCTAssertGreaterThan(expected.count, 3)
        for line in expected {
            let key = "seed-\(line[0])"
            var said = ""
            for words in [["/bin/files", "run", "/w", String(line[0]), "2000"], ["/bin/files", "state", "/w"]] {
                let guest = try await environment.open(key: key, image: "alpine:3.22.8", overlay: overlay)
                said += try await say(words, in: guest, backend)
                let closed = await environment.close(root: guest)
                XCTAssertTrue(closed)
            }
            let hash = SHA256.hash(data: Data(said.utf8)).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(hash, String(line[1]), "seed \(line[0]): not what Linux says; compare with files/record.sh")
        }
    }

    /// What a real Linux said is in `files/pipes.txt` (`files/record.sh`).
    func testNamedPipesAreAsOnLinux() async throws {
        let base = root.appendingPathComponent("base")
        try fm.createDirectory(at: base.appendingPathComponent("p"), withIntermediateDirectories: true)
        try program(into: base)
        let environment = try environment(pack(base, as: "base.tar.gz"))
        let guest = try await environment.open(key: "pipes", image: "alpine:3.22.8", overlay: nil)
        let said = try await say(["/bin/files", "pipes", "/p"], in: guest, environment.backend)
        let expected = try String(contentsOf: Self.source.appendingPathComponent("pipes.txt"), encoding: .utf8)
        for (line, wanted) in zip(said.split(separator: "\n"), expected.split(separator: "\n")) { XCTAssertEqual(line, wanted) }
        XCTAssertEqual(said.count, expected.count)
        // The host gets no such files: not every host has them.
        let store = try fm.subpathsOfDirectory(atPath: root.path).filter { $0.contains("/data/") }
        for path in store { XCTAssertEqual(try fm.attributesOfItem(atPath: root.appendingPathComponent(path).path)[.type] as? FileAttributeType, .typeRegular, path) }
        let closed = await environment.close(root: guest)
        XCTAssertTrue(closed)
    }

    /// A program goes to where nothing is, and takes care of that itself.
    func testAProgramsOwnFault() async throws {
        let base = root.appendingPathComponent("base")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try program(into: base)
        let environment = try environment(pack(base, as: "base.tar.gz")), guest = try await environment.open(key: "fault", image: "alpine:3.22.8", overlay: nil)
        let said = try await say(["/bin/files", "fault"], in: guest, environment.backend)
        XCTAssertEqual(said, "caught: true\n")
        let closed = await environment.close(root: guest)
        XCTAssertTrue(closed)
    }

    /// A program reads what was cut off a file it has mapped: with a real Linux it ends, here at most it does. Nothing of that
    /// may reach the app, also in a folder of the user's.
    func testCuttingWhatIsMapped() async throws {
        let base = root.appendingPathComponent("base"), folder = root.appendingPathComponent("user")
        for new in [base.appendingPathComponent("p"), folder] { try fm.createDirectory(at: new, withIntermediateDirectories: true) }
        try program(into: base)
        let environment = try environment(pack(base, as: "base.tar.gz")), backend = environment.backend
        var guest = try await environment.open(key: "cut", image: "alpine:3.22.8", overlay: nil)
        try backend.mount(folder, in: guest, at: "/user")
        var places = [("/big", "0:0"), ("/user/big", hostOwner)]
        #if os(Windows)
        places.removeLast() // Windows refuses to cut a file that is mapped, and so does the program's `truncate` in the user's folder.
        #endif
        for (path, owner) in places {
            let said = try await say(["/bin/files", "beyond", path], in: guest, backend)
            // As on Linux it is told so, by a signal; on a Windows host it finds zeros.
            XCTAssertTrue(["ok fault fault fault\n", "ok 0 0 1\n"].contains { said == $0 + "and goes on: 100644 \(owner) 100000 links 1 true\n" }, "\(path): \(said)")
        }
        #if !os(Windows)
        XCTAssertEqual(try fm.attributesOfItem(atPath: folder.appendingPathComponent("big").path)[.size] as? Int, 100_000)
        #endif

        // The app is ended while a file is cut for the guest, but not yet on the host: what the store has then is copied.
        let copy = root.appendingPathComponent("copy"), linux = root.appendingPathComponent("Linux")
        let said = try await say(["/bin/files", "cut", "/p/late"], in: guest, backend) { number in
            try await Task.sleep(for: .seconds(1))
            try self.fm.copyItem(at: linux, to: copy)
            _ = try await backend.run { backend.signal(number, 9) }
        }
        XCTAssertTrue(said.hasPrefix("100644 0:0 100004 links 1 "), said)
        var closed = await environment.close(root: guest)
        XCTAssertTrue(closed)
        try fm.removeItem(at: linux)
        try fm.moveItem(at: copy, to: linux)
        guest = try await environment.open(key: "cut", image: "alpine:3.22.8", overlay: nil)
        let after = try await say(["/bin/files", "state", "/p"], in: guest, backend)
        XCTAssertTrue(after.contains("\"late\" " + said), after)
        closed = await environment.close(root: guest)
        XCTAssertTrue(closed)
    }

    /// What was written stays, until the image or the overlay changes: then only the volumes do.
    func testAnUpdateLeavesTheVolumes() async throws {
        let base = root.appendingPathComponent("base")
        try fm.createDirectory(at: base.appendingPathComponent("etc/tool"), withIntermediateDirectories: true)
        try Data("of the image".utf8).write(to: base.appendingPathComponent("etc/tool/first.conf"))
        try Data("1".utf8).write(to: base.appendingPathComponent("etc/version"))
        try program(into: base)
        let first = try environment(pack(base, as: "1.tar.gz")), backend = first.backend, log = LinuxDaemonEngineTests.Log()
        let read = ["/bin/files", "cat", "/etc/version", "/etc/tool/first.conf", "/etc/tool/mine.conf", "/var/x/y", "/root/keep"]
        func open(_ environment: LinuxEnvironment, _ words: [String], volumes: [String] = ["/etc/tool", "/root"]) async throws -> String {
            let guest = try await environment.open(key: "p", image: "alpine:3.22.8", volumes: volumes, log: log.logger)
            let said = try await say(words, in: guest, backend), closed = await environment.close(root: guest)
            XCTAssertTrue(closed)
            return said
        }
        var said = try await open(first, ["/bin/files", "put", "/etc/version", "changed", "/etc/tool/mine.conf", "mine", "/var/x/y", "deep", "/root/keep", "kept"])
        XCTAssertEqual(said, "")
        said = try await open(first, read)
        XCTAssertEqual(said, "changed;of the image;mine;deep;kept;")
        XCTAssertEqual(log.all, [])

        try Data("2".utf8).write(to: base.appendingPathComponent("etc/version"))
        try Data("of the new image".utf8).write(to: base.appendingPathComponent("etc/tool/first.conf"))
        let second = try environment(pack(base, as: "2.tar.gz"))
        said = try await open(second, read)
        XCTAssertEqual(said, "2;of the image;mine;2;kept;", "a volume is its own from the first time on")
        XCTAssertEqual(log.all.count, 1)
        XCTAssertTrue(log.all.first?.hasSuffix("the plug-in or its image changed; cleared: /etc/version, /var/x/y") == true, "\(log.all)")

        // One no longer declared goes, and another begins with what is there.
        said = try await open(second, read, volumes: ["/etc/tool", "/var/x"])
        XCTAssertEqual(said, "2;of the image;mine;2;2;")
        XCTAssertTrue(log.all.last?.hasSuffix("a volume is not declared any more; cleared: /keep") == true, "\(log.all)")

        // Layers nobody uses go, and the storage of plugins that are gone.
        let states = root.appendingPathComponent("states")
        try fm.createDirectory(at: states.appendingPathComponent("p"), withIntermediateDirectories: true)
        await second.clean(states: states)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: second.images.folder.path).count, 1)
        said = try await open(second, read, volumes: ["/etc/tool", "/var/x"])
        XCTAssertEqual(said, "2;of the image;mine;2;2;")
        try fm.removeItem(at: states.appendingPathComponent("p"))
        await second.clean(states: states)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: second.images.folder.path), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: second.folder.appendingPathComponent("storage").path), [])
    }

    /// Entries of an archive that lead out of the root are left out; a layer whose folder would hide a link is refused.
    func testArchives() async throws {
        let base = root.appendingPathComponent("base"), long = String(repeating: "long-", count: 40)
        try fm.createDirectory(at: base.appendingPathComponent("usr/lib"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: base.appendingPathComponent("usr/lib/\(long)\u{e9}"))
        try program(into: base)
        try fm.createSymbolicLink(atPath: base.appendingPathComponent("lib").path, withDestinationPath: "usr/lib")
        let escape = "import tarfile,io;t=tarfile.open('x.tar','w')\n" + """
        def add(n,**k):
            i=tarfile.TarInfo(n); [setattr(i,a,b) for a,b in k.items()]; i.size=2 if i.type==tarfile.REGTYPE else 0; t.addfile(i,io.BytesIO(b'hi') if i.size else None)
        add('../out'); add('/abs'); add('a/../../b'); add('l',type=tarfile.SYMTYPE,linkname='/etc'); add('l/through'); add('dev/sda',type=tarfile.BLKTYPE)
        add('f'); add('g',type=tarfile.LNKTYPE,linkname='f'); add('h',type=tarfile.LNKTYPE,linkname='/nowhere'); add('f',mode=0o4755,uid=7,gid=8)
        t.close()
        """
        let isMade = try run([python, "-I", "-c", escape], in: root)
        #if os(Android)
        guard isMade else { throw XCTSkip("no Python there") }
        #else
        XCTAssertTrue(isMade)
        #endif
        let environment = try environment(pack(base, as: "base.tar.gz")), backend = environment.backend
        let guest = try await environment.open(key: "archives", image: "alpine:3.22.8", overlay: root.appendingPathComponent("x.tar"))
        let said = try await say(["/bin/files", "state", "/"], in: guest, backend)
        let closed = await environment.close(root: guest)
        XCTAssertTrue(closed)
        let lines = said.split(separator: "\n").filter { !["\"dev", "\"proc", "\"sys", "\"etc", "\"tmp", "\"bin", "\"indium", "\"usr\"", "\".\""].contains(where: $0.hasPrefix) }
        XCTAssertEqual(lines.map(String.init), [
            #""abs" 100644 0:0 2 links 1 0.0 8f434346648f6b96"#, #""f" 104755 7:8 2 links 1 0.0 8f434346648f6b96"#,
            #""g" 100644 0:0 2 links 1 0.0 8f434346648f6b96"#, #""l" 120777 0:0 4 links 1 0.0 /etc"#, #""lib" 120777 0:0 7 links 1 usr/lib"#,
            #""usr/lib" 40755 0:0 "#, "\"usr/lib/\(long)\u{e9}\" 100644 0:0 1 links 1 ca978112ca1bbdca",
        ])

        let bad = root.appendingPathComponent("bad")
        try fm.createDirectory(at: bad.appendingPathComponent("lib"), withIntermediateDirectories: true)
        do {
            _ = try await environment.open(key: "archives", image: "alpine:3.22.8", overlay: pack(bad, as: "bad.tar.gz"))
            XCTFail("a folder over a link")
        } catch { XCTAssertTrue("\(error.localizedDescription)".contains("/lib is a folder, but in the image a link to usr/lib"), error.localizedDescription) }
    }

    /// A folder of the app's takes the names its disk takes, and says so. TEST_DISK: a folder on another disk (exFAT) to try it with.
    func testNamesInTheAppsFolders() async throws {
        let disk = ProcessInfo.processInfo.environment["TEST_DISK"].map { URL(fileURLWithPath: $0) } ?? root!
        let base = root.appendingPathComponent("base"), shared = disk.appendingPathComponent("shared-\(UUID().uuidString)"), others = root.appendingPathComponent("others")
        defer { try? fm.removeItem(at: shared) }
        for folder in [base, shared, others] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        try program(into: base)
        // Not every disk has links.
        try? fm.createSymbolicLink(atPath: shared.appendingPathComponent("old").path, withDestinationPath: others.path)
        let environment = try environment(pack(base, as: "base.tar.gz")), backend = environment.backend
        let guest = try await environment.open(key: "names", image: "alpine:3.22.8")
        try await backend.run { try backend.mount(shared, in: guest, at: "/indium/tasks/1") }
        let names = ["a:b", "caf\u{e9}", "aux.txt", String(repeating: "n", count: 256), String(repeating: "\u{4e2d}", count: 85)]
        var said = try await say(["/bin/files", "names", "/indium/tasks/1"] + names, in: guest, backend)
        let can = FolderAbilities(of: shared)
        let taken = [!can.forbidden.contains(":"), true, !can.reserved]
        XCTAssertEqual(said, taken.map { $0 ? "ok;" : "22;" }.joined() + "36;ok;")
        said = try await say(["/bin/files", "names", "/tmp"] + names, in: guest, backend)
        XCTAssertEqual(said, "ok;ok;ok;36;ok;", "the root takes all that Linux does")
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: shared.path).map(\.precomposedStringWithCanonicalMapping)), Set([0, 1, 2].filter { taken[$0] }.map { names[$0] } + [names[4]]))

        said = try await say(["/bin/files", "abilities", "/indium/tasks/1"], in: guest, backend)
        func bit(_ yes: Bool) -> Int { yes ? 1 : 0 }
        XCTAssertEqual(said, "case_sensitive=\(bit(can.caseSensitive)) forbidden=\(can.forbidden) max_file=\(can.maxFile ?? 0) max_name=255 mode=direct names=utf8 normalized=\(bit(can.normalized)) "
            + "permissions=\(bit(can.permissions)) reserved=\(bit(can.reserved)) sparse=\(bit(can.sparse)) type=\(can.type)\n")
        said = try await say(["/bin/files", "abilities", "/tmp"], in: guest, backend)
        XCTAssertEqual(said, "case_sensitive=1 forbidden= max_file=0 max_name=255 mode=escape names=bytes normalized=0 permissions=1 reserved=0 sparse=1 type=indium\n")
        said = try await say(["/bin/files", "cat", "/proc/self/mounts"], in: guest, backend)
        XCTAssertEqual(said.split(separator: "\n").sorted(), [";", "devpts /dev/pts devpts rw 0 0", "indium /indium/tasks/1 shared rw,direct 0 0", "none /indium/settings dbfs ro 0 0", "none /sys dbfs ro 0 0",
                                                              "overlay / overlay rw,escape 0 0", "proc /proc proc rw 0 0"])
        let closed = await environment.close(root: guest)
        XCTAssertTrue(closed)
    }

    /// The processor's own instructions for hashes are announced (`AT_HWCAP`), and give what they give outside.
    func testHashes() async throws {
        let base = root.appendingPathComponent("base")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try program(into: base)
        let environment = try environment(pack(base, as: "base.tar.gz")), backend = environment.backend
        let guest = try await environment.open(key: "hashes", image: "alpine:3.22.8")
        let said = try await say(["/bin/files", "hashes"], in: guest, backend), about = try await say(["/bin/files", "cat", "/proc/cpuinfo"], in: guest, backend)
        let closed = await environment.close(root: guest)
        XCTAssertTrue(closed)

        let data = Data((0..<4096).map { UInt8(truncatingIfNeeded: ($0 * 7 + $0) >> 8) })
        func all(_ hash: (Data) -> Data) -> String {
            hash((0..<600).reduce(into: Data()) { $0 += hash(data[($1 % 17)..<($1 % 17 + $1 * 5)]) }).map { String(format: "%02x", $0) }.joined()
        }
        func crc(_ polynomial: UInt32) -> (Data) -> Data {
            { data in
                var crc = ~UInt32(0)
                for byte in data {
                    crc ^= UInt32(byte)
                    for _ in 0..<8 { crc = crc >> 1 ^ (crc & 1 == 1 ? polynomial : 0) }
                }
                return withUnsafeBytes(of: (~crc).bigEndian) { Data($0) }
            }
        }
        XCTAssertEqual(said, """
        sha1 \(all { Data(Insecure.SHA1.hash(data: $0)) })
        sha256 \(all { Data(SHA256.hash(data: $0)) })
        sha512 \(all { Data(SHA512.hash(data: $0)) })
        crc32 \(all(crc(0xedb8_8320)))
        crc32c \(all(crc(0x82f6_3b78)))

        """)
        for name in ["aes", "pmull", "sha1", "sha2", "crc32", "sha512"] { XCTAssertTrue(about.contains(" \(name)"), name) }
    }

    /// Every container has ports of its own, and only it and the app come to them.
    func testPortsAreTheAppsOnly() async throws {
        let base = root.appendingPathComponent("base")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try program(into: base)
        let environment = try environment(pack(base, as: "base.tar.gz")), backend = environment.backend
        let first = try await environment.open(key: "ports", image: "alpine:3.22.8"), second = try await environment.open(key: "ports2", image: "alpine:3.22.8")
        async let a = say(["/bin/files", "greet", "7310", "a"], in: first, backend) { try await self.ask($0, "one") }
        async let b = say(["/bin/files", "greet", "7310", "b"], in: second, backend) { try await self.ask($0, "two") }
        let said = try await [a, b]
        XCTAssertEqual(said, ["", ""])
        for guest in [first, second] {
            let closed = await environment.close(root: guest)
            XCTAssertTrue(closed)
        }
        XCTAssertNil(backend.connect(1, port: 7310), "nobody listens any more")
    }

    /// Connects to the greeter of a container and checks what it says.
    private func ask(_ number: Int32, _ word: String) async throws {
        let fd = try await { () -> Int32 in
            for _ in 0..<200 {
                if let fd = LinuxBackend.shared.connect(number, port: 7310) { return fd }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw CocoaError(.fileNoSuchFile)
        }()
        let answer = try await Task.detached { try talk(fd, word) }.value
        XCTAssertEqual(String(answer.dropFirst()), " heard \(word); same cid true, port 7310, from 2, taken true, others 0 104 104 104 0 ")
    }

    func testWhatMayBeAVolume() throws {
        func manifest(_ volumes: String) throws -> PluginArea { try JSONDecoder().decode(PluginArea.self, from: Data(#"{"env": "linux", "volumes": \#(volumes)}"#.utf8)) }
        XCTAssertEqual(try manifest(#"["/root/.config/rclone", "/var/lib/my-tool"]"#).volumes, ["/root/.config/rclone", "/var/lib/my-tool"])
        for bad in ["/", "", "root", "/a/../b", "/a//b", "/a/", "/./a", "/indium/data", "/proc", "/sys/x", "/dev/shm", "/tmp/x"] {
            XCTAssertThrowsError(try manifest("[\"\(bad)\"]"), bad)
        }
    }
}
