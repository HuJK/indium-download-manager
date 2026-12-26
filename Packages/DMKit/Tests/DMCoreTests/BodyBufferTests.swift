@testable import DMCore
import XCTest

final class BodyBufferTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [String] = []
        var all: [String] { lock.withLock { _all } }
        func add(_ what: String) { lock.withLock { _all.append(what) } }
    }

    func testHoldsAndGoesOnByTurns() async throws {
        let log = Log(), buffer = BodyBuffer(most: 100, hold: { log.add($0 ? "hold" : "on") }, left: { log.add("left") })
        for i in 0..<12 { buffer.add(Data(repeating: UInt8(i), count: 10)) }
        XCTAssertEqual(log.all, ["hold"])
        XCTAssertTrue(buffer.isFull)
        for i in 0..<9 {
            let part = try await buffer.next()
            XCTAssertEqual(part, Data(repeating: UInt8(i), count: 10))
        }
        XCTAssertEqual(log.all, ["hold"])
        _ = try await buffer.next()
        XCTAssertEqual(log.all, ["hold", "on"])
        buffer.finish(URLError(.timedOut))
        // What is here comes before the failure, and that once.
        for _ in 0..<2 { let part = try await buffer.next(); XCTAssertNotNil(part) }
        do { _ = try await buffer.next(); XCTFail() } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        let after = try await buffer.next()
        XCTAssertNil(after)
        buffer.leave()
        XCTAssertEqual(log.all, ["hold", "on"], "it was over")
    }

    func testAReaderThatWaitsAndGoes() async throws {
        let log = Log(), buffer = BodyBuffer(left: { log.add("left") })
        let waiting = Task { try await buffer.next() }
        try await Task.sleep(nanoseconds: 50_000_000)
        buffer.add(Data([1]))
        let first = try await waiting.value
        XCTAssertEqual(first, Data([1]))
        let cancelled = Task { try await buffer.next() }
        try await Task.sleep(nanoseconds: 50_000_000)
        cancelled.cancel()
        let nothing = try await cancelled.value
        XCTAssertNil(nothing)
        XCTAssertEqual(log.all, ["left"])
        buffer.add(Data([2]))
        let after = try await buffer.next()
        XCTAssertNil(after)
        XCTAssertEqual(log.all, ["left"])
    }

    /// Nobody has the body any more, read or not.
    func testABodyThatIsDropped() async throws {
        let log = Log()
        do { _ = HTTPBody(BodyBuffer(left: { log.add("left") }), cancel: {}) }
        XCTAssertEqual(log.all, ["left"])
        var iterator: HTTPBody.AsyncIterator?
        do {
            let buffer = BodyBuffer(left: { log.add("again") })
            buffer.add(Data([1]))
            iterator = HTTPBody(buffer, cancel: {}).makeAsyncIterator()
        }
        let part = try await iterator?.next()
        XCTAssertEqual(part, Data([1]), "the iterator keeps it")
        XCTAssertEqual(log.all, ["left"])
        iterator = nil
        XCTAssertEqual(log.all, ["left", "again"])
    }

    /// Many threads: nothing is lost, and nothing waits for good.
    func testManyAtOnce() async throws {
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let gate = DispatchSemaphore(value: 1), buffer = BodyBuffer(most: 5_000, hold: { if $0 { gate.wait() } else { gate.signal() } }, left: {})
                    Thread.detachNewThread {
                        for _ in 0..<20_000 {
                            gate.wait()
                            gate.signal()
                            buffer.add(Data(count: 100))
                        }
                        buffer.finish()
                    }
                    var count = 0
                    while let part = try await buffer.next() { count += part.count }
                    return count
                }
            }
            for try await count in group { XCTAssertEqual(count, 2_000_000) }
        }
    }
}
