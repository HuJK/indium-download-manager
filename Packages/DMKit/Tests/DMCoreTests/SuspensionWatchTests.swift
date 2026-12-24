import DMCore
import Foundation
import XCTest

final class SuspensionWatchTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        let start = ContinuousClock.now
        var passed = Duration.zero
        var now: ContinuousClock.Instant { start + passed }
    }

    private func watch(_ clock: Clock) -> SuspensionWatch {
        SuspensionWatch(interval: .zero) { clock.now }
    }

    func testAMomentAwayIsNoSuspension() {
        let clock = Clock(), watch = watch(clock)
        watch.enteredBackground()
        clock.passed += .seconds(2)
        XCTAssertFalse(watch.enteredForeground())
    }

    func testRunningOnInTheBackgroundIsNoSuspension() {
        let clock = Clock(), watch = watch(clock)
        watch.enteredBackground()
        for _ in 0..<600 {
            clock.passed += .seconds(1)
            watch.tick()
        }
        XCTAssertFalse(watch.enteredForeground(), "ten minutes with a permit, ticking all along")
    }

    func testTicksThatStoppedAreASuspension() {
        let clock = Clock(), watch = watch(clock)
        watch.enteredBackground()
        clock.passed += .seconds(1)
        watch.tick()
        clock.passed += .seconds(40)
        XCTAssertTrue(watch.enteredForeground())
    }

    /// Suspended, then woken in the background for a while (a background task), then brought to the front.
    func testASuspensionInTheMiddleCounts() {
        let clock = Clock(), watch = watch(clock)
        watch.enteredBackground()
        clock.passed += .seconds(30)
        watch.tick()
        for _ in 0..<10 {
            clock.passed += .seconds(1)
            watch.tick()
        }
        XCTAssertTrue(watch.enteredForeground())
        watch.enteredBackground()
        clock.passed += .seconds(1)
        XCTAssertFalse(watch.enteredForeground(), "each stay in the background on its own")
    }

    func testTheBackgroundAgainKeepsWhatWasSeen() {
        let clock = Clock(), watch = watch(clock)
        watch.enteredBackground()
        clock.passed += .seconds(60)
        watch.enteredBackground()
        XCTAssertTrue(watch.enteredForeground())
    }

    func testTheForegroundWithoutABackgroundIsNoSuspension() {
        let clock = Clock(), watch = watch(clock)
        clock.passed += .seconds(100)
        XCTAssertFalse(watch.enteredForeground())
    }

    /// The app runs on in the background (a Picture in Picture window), was suspended, and runs again.
    func testASuspensionIsToldOnceWhileStillInTheBackground() {
        let clock = Clock(), watch = watch(clock)
        watch.enteredBackground()
        clock.passed += .seconds(1)
        XCTAssertFalse(watch.resumedInBackground())
        clock.passed += .seconds(60)
        XCTAssertTrue(watch.resumedInBackground())
        clock.passed += .seconds(1)
        XCTAssertFalse(watch.resumedInBackground(), "told already")
        XCTAssertFalse(watch.enteredForeground(), "and dealt with")
    }

    func testTheTimerTicks() async throws {
        let watch = SuspensionWatch(gap: .milliseconds(1500), interval: .milliseconds(100))
        watch.enteredBackground()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertFalse(watch.enteredForeground(), "the timer kept it from looking like a pause")
    }
}
