import CNativeGate
import Darwin
import XCTest

/// What the system takes back while the app is suspended, put back by the gate (gate.h). The system does not take
/// sockets back on a Mac, so the tests do it themselves: the socket under the number is swapped for a useless one,
/// which leaves the number as the library knows it, the port free and the kqueue without its registration.
private typealias Event = kevent

final class SocketsComeBackTests: XCTestCase {
    private var queue: Int32 = -1
    private var opened: [Int32] = []

    override func setUp() { queue = kqueue() }
    override func tearDown() {
        opened.forEach { _ = indium_close($0) }
        _ = indium_close(queue)
    }

    private func address(_ port: UInt16 = 0) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    private func port(_ fd: Int32) -> UInt16 {
        var got = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &got) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
        return UInt16(bigEndian: got.sin_port)
    }

    /// A socket the way a library makes one through the gate, waited for with `tag` in the kqueue.
    private func made(_ type: Int32, listening: Bool, tag: Int) -> Int32 {
        let fd = indium_socket(AF_INET, type, 0)
        opened.append(fd)
        var one: Int32 = 1
        _ = indium_setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        XCTAssertEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC, "not for the programs that the app starts")
        var here = address()
        XCTAssertEqual(withUnsafePointer(to: &here) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { indium_bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }, 0)
        if listening { XCTAssertEqual(indium_listen(fd, 8), 0) }
        var wait = Event(ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0, data: 0, udata: UnsafeMutableRawPointer(bitPattern: tag))
        XCTAssertEqual(indium_kevent(queue, &wait, 1, nil, 0, nil), 0)
        return fd
    }

    /// What the system does: everything on it fails from now on, and its port is free. The number and what was set on
    /// it (blocking, close-on-exec) stay: the system takes the network part, not the descriptor.
    private func takeBack(_ fd: Int32, as type: Int32) {
        let flags = fcntl(fd, F_GETFL), descriptor = fcntl(fd, F_GETFD)
        let useless = socket(AF_INET, type, 0)
        _ = fcntl(useless, F_SETFL, flags)
        XCTAssertEqual(dup2(useless, fd), fd)
        _ = fcntl(fd, F_SETFD, descriptor)
        close(useless)
    }

    /// The tags kqueue reports within a second.
    private func ready() -> [Int] {
        var events = [Event](repeating: Event(), count: 8)
        var limit = timespec(tv_sec: 1, tv_nsec: 0)
        let count = indium_kevent(queue, nil, 0, &events, 8, &limit)
        return events.prefix(max(0, Int(count))).map { Int(bitPattern: $0.udata) }
    }

    private func dial(_ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var there = address(port)
        let result = withUnsafePointer(to: &there) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        close(fd)
        return result
    }

    private func resumed() -> (Int32, Int32) {
        var replaced: Int32 = 0, failed: Int32 = 0
        indium_gate_resumed(&replaced, &failed)
        return (replaced, failed)
    }

    func testAListenerComesBackWhereTheLibraryHadIt() {
        let listener = made(SOCK_STREAM, listening: true, tag: 7)
        let port = port(listener)
        takeBack(listener, as: SOCK_STREAM)
        XCTAssertEqual(dial(port), -1, "nobody listens there any more")

        indium_gate_resume()
        XCTAssertEqual(ready(), [], "put back on the next wait, before it waits")
        XCTAssertEqual(resumed().0, 1)
        XCTAssertEqual(self.port(listener), port)
        XCTAssertEqual(fcntl(listener, F_GETFL) & O_NONBLOCK, O_NONBLOCK)
        XCTAssertEqual(fcntl(listener, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
        var reuse: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, &size)
        XCTAssertNotEqual(reuse, 0, "its settings came back")

        XCTAssertEqual(dial(port), 0)
        XCTAssertEqual(ready(), [7], "the kqueue tells the library, with the library's own tag")
        let client = indium_accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(client, 0)
        XCTAssertEqual(fcntl(client, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
        close(client)
    }

    func testUDPComesBackAndAConnectionDoesNot() {
        let receiver = made(SOCK_DGRAM, listening: false, tag: 9)
        let port = port(receiver)
        let listener = made(SOCK_STREAM, listening: true, tag: 1)
        let client = indium_socket(AF_INET, SOCK_STREAM, 0)
        opened.append(client)
        var there = address(self.port(listener))
        XCTAssertEqual(withUnsafePointer(to: &there) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { indium_connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }, 0)
        takeBack(receiver, as: SOCK_DGRAM)

        indium_gate_resume()
        _ = ready()
        XCTAssertEqual(resumed().0, 2, "the receiver and the listener; the connection is not touched")
        XCTAssertEqual(self.port(receiver), port)
        let sender = socket(AF_INET, SOCK_DGRAM, 0)
        var to = address(port)
        let sent = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(sender, "hi", 2, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        close(sender)
        XCTAssertEqual(sent, 2)
        XCTAssertEqual(ready(), [9])
        var buffer = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(recv(receiver, &buffer, 8, 0), 2)
    }

    func testNothingIsReplacedWithoutAResume() {
        let listener = made(SOCK_STREAM, listening: true, tag: 3)
        takeBack(listener, as: SOCK_STREAM)
        let before = resumed()
        _ = ready()
        XCTAssertEqual(resumed().0, before.0)
        XCTAssertEqual(port(listener), 0, "still the useless one")
    }

    /// A socket closed behind the gate's back, its number taken by a file: the file is left alone.
    func testANumberThatIsNoLongerASocketIsLeftAlone() throws {
        let listener = made(SOCK_STREAM, listening: true, tag: 4)
        close(listener)
        opened.removeAll { $0 == listener }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: Data("keep".utf8))
        defer { try? FileManager.default.removeItem(at: file) }
        let fd = open(file.path, O_RDWR)
        defer { close(fd) }
        if fd != listener { throw XCTSkip("the number went elsewhere") }

        indium_gate_resume()
        _ = ready()
        XCTAssertEqual(resumed().1, 1)
        var status = stat()
        XCTAssertEqual(fstat(fd, &status), 0)
        XCTAssertEqual(status.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "keep")
    }
}
